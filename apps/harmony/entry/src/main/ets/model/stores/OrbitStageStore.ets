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
  TimelineItemDto
} from '../OrbitTypes';
import { OrbitTokens } from '../../theme/OrbitTokens';
import { OrbitStageBridge } from '../OrbitCoreBridge';
import { orbitLogWarn } from '../OrbitLogger';
import { OrbitPerfProbe } from '../OrbitPerfProbe';
import {
  OrbitStageTurnModel,
  OrbitTimelineItemModel,
  deriveTimelineItemKey
} from '../viewmodels/OrbitStageModels';
import {
  OrbitStageRow,
  OrbitStageRowsDataSource,
  projectTurnToStageRows,
  reconcileStageRowsInPlace
} from '../viewmodels/OrbitStageRows';
import {
  ActiveTurnAgentStatusInput,
  hasStreamingAssistantMessage,
  resolveActiveTurnKeyFromState
} from '../../components/stage/StageFoldLogic';

export const ORBIT_STAGE_TAIL_LIMIT_COMPACT: number = 24;
export const ORBIT_STAGE_TAIL_LIMIT_WIDE: number = 40;
export const ORBIT_STAGE_OLDER_PAGE_SIZE: number = 6;
export const ORBIT_STAGE_REMOTE_OLDER_EVENTS: number = 60;
const MAX_CACHED_STAGE_SESSIONS: number = 8;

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

interface CachedTurnRowsEntry {
  sig: string;
  rows: OrbitStageRow[];
}

@ObservedV2
export class OrbitStageSession {
  readonly key: string;
  readonly hostId: string;
  readonly agentId: string;
  @Trace public revision: number = 0;
  @Trace public commitRevision: number = 0;
  @Trace public auxRevision: number = 0;
  @Trace turns: OrbitStageTurnModel[] = [];
  @Trace stageRows: OrbitStageRow[] = [];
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
  pendingOlderPrevOldestSeq: number = 0;
  pendingOlderPrevFirstKey: string = '';
  loadingOlderStartedAtMs: number = 0;
  generation: number = 0;
  lastAccessOrder: number = 0;

  private turnByKey: Map<string, OrbitStageTurnModel> = new Map<string, OrbitStageTurnModel>();
  private permByKey: Map<string, OrbitTimelineItemModel> = new Map<string, OrbitTimelineItemModel>();
  private questionByKey: Map<string, OrbitTimelineItemModel> = new Map<string, OrbitTimelineItemModel>();
  private cachedTurnRows: Map<string, CachedTurnRowsEntry> = new Map<string, CachedTurnRowsEntry>();

  constructor(hostId: string, agentId: string) {
    this.hostId = hostId;
    this.agentId = agentId;
    this.key = stageSessionKey(hostId, agentId);
    this.stageRowsDataSource = new OrbitStageRowsDataSource(this.stageRows);
  }

  public getTurnByKey(turnKey: string): OrbitStageTurnModel | undefined {
    return this.turnByKey.get(turnKey);
  }

  public registerTurn(turn: OrbitStageTurnModel): void {
    this.turnByKey.set(turn.turnKey, turn);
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
    this.turnByKey.clear();
    this.cachedTurnRows.clear();
  }

  /**
   * Projects `turns` into flattened `stageRows` with O(1) per-turn caching so 40Hz streaming
   * updates to the tail turn never re-project historical turns, and reconciles `stageRows`
   * in-place to preserve `Repeat.virtualScroll` item identity.
   */
  public rebuildStageRows(canForkSession: boolean = true): void {
    const turnCount = this.turns.length;
    if (turnCount === 0) {
      if (this.stageRows.length > 0) {
        const prevLen = this.stageRows.length;
        this.stageRows.splice(0, prevLen);
        this.stageRowsDataSource.notifyDelete(0, prevLen);
      }
      this.cachedTurnRows.clear();
      return;
    }

    const activeKey = this.activeTurnKey;
    const loadingTop = this.hasOlderHistory;
    const flat: OrbitStageRow[] = [];
    const liveKeys: Set<string> = new Set<string>();

    for (let i = 0; i < turnCount; i++) {
      const turn = this.turns[i];
      turn.plainTurnIndex = i;
      liveKeys.add(turn.turnKey);
      const isTurnActive = activeKey.length > 0 && turn.turnKey === activeKey;
      const isLastTurn = i === turnCount - 1;
      const sig =
        `${turn.patchRevision}|${i === 0 ? 1 : 0}|${isTurnActive ? 1 : 0}|${isLastTurn ? 1 : 0}|${canForkSession ? 1 : 0}|${i === 0 && loadingTop ? 1 : 0}`;
      const cached = this.cachedTurnRows.get(turn.turnKey);
      let rows: OrbitStageRow[];
      if (cached !== undefined && cached.sig === sig) {
        rows = cached.rows;
      } else {
        rows = projectTurnToStageRows(turn, {
          turnListIndex: i,
          isTurnActive: isTurnActive,
          isLastTurn: isLastTurn,
          canForkSession: canForkSession,
          loadingOlderAtTop: loadingTop
        });
        this.cachedTurnRows.set(turn.turnKey, { sig: sig, rows: rows });
      }
      for (let r = 0; r < rows.length; r++) {
        flat.push(rows[r]);
      }
    }

    if (this.cachedTurnRows.size > liveKeys.size) {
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

    reconcileStageRowsInPlace(this.stageRows, flat, this.stageRowsDataSource);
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
      const sig =
        `${turn.patchRevision}|${i === 0 ? 1 : 0}|${isTurnActive ? 1 : 0}|${isLastTurn ? 1 : 0}|${canForkSession ? 1 : 0}|${i === 0 && loadingTop ? 1 : 0}`;
      const rows = projectTurnToStageRows(turn, {
        turnListIndex: i,
        isTurnActive: isTurnActive,
        isLastTurn: isLastTurn,
        canForkSession: canForkSession,
        loadingOlderAtTop: loadingTop
      });
      this.cachedTurnRows.set(turn.turnKey, { sig: sig, rows: rows });
      for (let r = 0; r < rows.length; r++) {
        newHeadRows.push(rows[r]);
      }
    }

    // If `replacedOldHeadTurnKeys` was empty (pure prepend), the former index-0 turn is now at
    // index `prependedTurnCount > 0`. Update its first row's `topMarginVp` to `SPACE_SECTION`
    // in place and refresh its cache signature so future `rebuildStageRows` calls still hit cache.
    if (replacedOldHeadTurnKeys.length === 0 && prependedTurnCount < turnCount) {
      const formerFirst = this.turns[prependedTurnCount];
      const prevCached = this.cachedTurnRows.get(formerFirst.turnKey);
      if (prevCached !== undefined && prevCached.rows.length > 0) {
        if (prevCached.rows[0].topMarginVp !== OrbitTokens.SPACE_SECTION) {
          prevCached.rows[0].topMarginVp = OrbitTokens.SPACE_SECTION;
        }
        const isTurnActive = activeKey.length > 0 && formerFirst.turnKey === activeKey;
        const isLastTurn = prependedTurnCount === turnCount - 1;
        prevCached.sig =
          `${formerFirst.patchRevision}|0|${isTurnActive ? 1 : 0}|${isLastTurn ? 1 : 0}|${canForkSession ? 1 : 0}|0`;
      }
    }

    // Remove stale cache entries for replaced head turn keys that no longer exist in `turns`.
    for (let i = 0; i < replacedOldHeadTurnKeys.length; i++) {
      const oldKey = replacedOldHeadTurnKeys[i];
      if (this.turnByKey.get(oldKey) === undefined) {
        this.cachedTurnRows.delete(oldKey);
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
      const reusedByKey: Map<string, OrbitStageRow> = new Map<string, OrbitStageRow>();
      for (let k = 0; k < suffixMatched; k++) {
        const existingRow = this.stageRows[oldHeadRowCount - 1 - k];
        const nextRow = newHeadRows[newHeadRows.length - 1 - k];
        if (existingRow !== nextRow) {
          existingRow.syncFrom(nextRow);
          newHeadRows[newHeadRows.length - 1 - k] = existingRow;
        }
        reusedByKey.set(existingRow.rowKey, existingRow);
      }
      // Keep `cachedTurnRows` pointing to the exact reused `OrbitStageRow` instances.
      for (let i = 0; i < prependedTurnCount; i++) {
        const entry = this.cachedTurnRows.get(this.turns[i].turnKey);
        if (entry !== undefined) {
          for (let r = 0; r < entry.rows.length; r++) {
            const reused = reusedByKey.get(entry.rows[r].rowKey);
            if (reused !== undefined && entry.rows[r] !== reused) {
              entry.rows[r] = reused;
            }
          }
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
      this.stageRows.splice(0, 0, ...insertRows);
      this.stageRowsDataSource.notifyAdd(0, insertCount);
    }
  }

  public updateActiveTurnKeyFromAgent(
    nextActiveTurnKey: string,
    canForkSession: boolean = true
  ): void {
    if (this.activeTurnKey === nextActiveTurnKey) {
      return;
    }
    this.activeTurnKey = nextActiveTurnKey;
    for (let i = 0; i < this.turns.length; i++) {
      const turnModel = this.turns[i];
      turnModel.syncActiveTurnFlags(
        nextActiveTurnKey.length > 0 && turnModel.turnKey === nextActiveTurnKey
      );
    }
    this.rebuildStageRows(canForkSession);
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
    const nextModels: OrbitStageTurnModel[] = [];
    for (let i = 0; i < turnDtos.length; i++) {
      const dto = turnDtos[i];
      let model = this.turnByKey.get(dto.key);
      if (model !== undefined) {
        model.patchFromDto(dto);
      } else {
        model = new OrbitStageTurnModel(dto);
        this.turnByKey.set(model.turnKey, model);
      }
      nextModels.push(model);
    }
    if (this.turns.length > 0) {
      this.turns.splice(0, this.turns.length, ...nextModels);
    } else if (nextModels.length > 0) {
      this.turns.push(...nextModels);
    }
    this.pruneTurnIndexToCurrentTurns();

    const lastTurn = this.turns.length > 0 ? this.turns[this.turns.length - 1] : null;
    this.activeTurnKey = isRunning && lastTurn !== null ? lastTurn.turnKey : '';
    for (let i = 0; i < this.turns.length; i++) {
      const turnModel = this.turns[i];
      turnModel.syncActiveTurnFlags(
        this.activeTurnKey.length > 0 && turnModel.turnKey === this.activeTurnKey
      );
    }
    this.totalTurnCount = this.turns.length;
    this.windowStartTurnIndex = 0;
    this.hasOlderTurns = false;
    this.hasOlderRemoteHistory = false;
    this.hasOlderHistory = false;
    this.latestSeq = lastTurn !== null ? lastTurn.anchorSeq : 0;
    this.rebuildStageRows(canForkSession);
    this.commitRevision += 1;
  }

  public pruneTurnIndexToCurrentTurns(): void {
    const liveKeys: Set<string> = new Set<string>();
    for (let i = 0; i < this.turns.length; i++) {
      liveKeys.add(this.turns[i].turnKey);
    }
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

  public applyPendingPermissions(dtos: TimelineItemDto[]): void {
    const nextList: OrbitTimelineItemModel[] = [];
    const nextKeys: Set<string> = new Set<string>();
    for (let i = 0; i < dtos.length; i++) {
      const dto = dtos[i];
      const key = deriveTimelineItemKey(dto);
      nextKeys.add(key);
      let model = this.permByKey.get(key);
      if (model !== undefined) {
        model.patchFromDto(dto);
      } else {
        model = new OrbitTimelineItemModel(dto);
        this.permByKey.set(key, model);
      }
      nextList.push(model);
    }
    const stale: string[] = [];
    this.permByKey.forEach((_v: OrbitTimelineItemModel, k: string): void => {
      if (!nextKeys.has(k)) {
        stale.push(k);
      }
    });
    for (let i = 0; i < stale.length; i++) {
      this.permByKey.delete(stale[i]);
    }
    this.pendingPermissions = nextList;
  }

  public applyPendingQuestions(dtos: TimelineItemDto[]): void {
    const nextList: OrbitTimelineItemModel[] = [];
    const nextKeys: Set<string> = new Set<string>();
    for (let i = 0; i < dtos.length; i++) {
      const dto = dtos[i];
      const key = deriveTimelineItemKey(dto);
      nextKeys.add(key);
      let model = this.questionByKey.get(key);
      if (model !== undefined) {
        model.patchFromDto(dto);
      } else {
        model = new OrbitTimelineItemModel(dto);
        this.questionByKey.set(key, model);
      }
      nextList.push(model);
    }
    const stale: string[] = [];
    this.questionByKey.forEach((_v: OrbitTimelineItemModel, k: string): void => {
      if (!nextKeys.has(k)) {
        stale.push(k);
      }
    });
    for (let i = 0; i < stale.length; i++) {
      this.questionByKey.delete(stale[i]);
    }
    this.pendingQuestions = nextList;
  }
}

export interface OrbitStageDeltaAppliedCallback {
  onDeltaApplied(session: OrbitStageSession, delta: AgentStageDeltaDto): void;
}

/**
 * Domain store for active & LRU-cached (up to 4) semantic Stage sessions.
 * Implements the 8-step in-place `@ObservedV2` `applyDelta` pipeline, strict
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
  private accessClock: number = 0;
  private currentTailLimit: number = ORBIT_STAGE_TAIL_LIMIT_COMPACT;
  private inFlightGenByKey: Map<string, number> = new Map<string, number>();
  private inFlightPromiseByKey: Map<string, Promise<boolean>> = new Map<string, Promise<boolean>>();
  private pendingRefetchByKey: Set<string> = new Set<string>();
  private appliedCallback: OrbitStageDeltaAppliedCallback | null = null;

  public bindBridge(bridge: OrbitStageBridge | null): void {
    this.bridge = bridge;
  }

  public setDeltaAppliedCallback(cb: OrbitStageDeltaAppliedCallback | null): void {
    this.appliedCallback = cb;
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

  public activateSession(hostId: string, agentId: string): OrbitStageSession | null {
    if (hostId.length === 0 || agentId.length === 0) {
      this.clearActiveSession();
      return null;
    }
    const prev = this.activeSession;
    const next = this.getOrCreateSession(hostId, agentId);
    if (prev !== null && prev.key !== next.key) {
      // Bump previous session generation so any in-flight responses for the old session drop cleanly.
      prev.generation += 1;
    }
    this.activeSession = next;
    this.syncActiveSessionMirrors(next);
    return next;
  }

  public clearActiveSession(): void {
    if (this.activeSession !== null) {
      this.activeSession.generation += 1;
    }
    this.activeSession = null;
    this.activeRevision = 0;
    this.activeCommitRevision = 0;
    this.activeAuxRevision = 0;
    this.activePendingPlanApproval = null;
    this.activeTurnKey = '';
  }

  public dropSession(hostId: string, agentId: string): void {
    const key = stageSessionKey(hostId, agentId);
    const existing = this.sessionByKey.get(key);
    if (existing !== undefined) {
      existing.generation += 1;
      this.sessionByKey.delete(key);
      if (this.activeSession !== null && this.activeSession.key === key) {
        this.activeSession = null;
        this.activeRevision = 0;
        this.activeCommitRevision = 0;
        this.activeAuxRevision = 0;
        this.activePendingPlanApproval = null;
        this.activeTurnKey = '';
      }
    }
  }

  public trimBackgroundCaches(): void {
    const activeKey = this.activeSession !== null ? this.activeSession.key : '';
    const keysToDrop: string[] = [];
    this.sessionByKey.forEach((_sess: OrbitStageSession, k: string): void => {
      if (k !== activeKey && !this.isSessionPinned(k)) {
        keysToDrop.push(k);
      }
    });
    for (let i = 0; i < keysToDrop.length; i++) {
      this.sessionByKey.delete(keysToDrop[i]);
    }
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
    generation: number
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
      if (mustApplyAux) {
        session.applyPendingPermissions(delta.pending_permissions ?? []);
        session.applyPendingQuestions(delta.pending_questions ?? []);
        session.pendingPlanApproval = delta.pending_plan_approval ?? null;
        session.sessionDiffs = delta.session_turn_diffs ?? [];
        session.insights = delta.insights ?? null;
        session.auxRevision = incomingAuxRev;
      }

      // Step 4: On reset, clear turn list while keeping `turnByKey` intact until Step 6
      // prunes stale keys, so prepended history pages reuse existing turn models and preserve
      // user-expanded step/tool disclosures in place.
      const prevFirstTurnKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
      const prevActiveTurnKey = session.activeTurnKey;
      const prevHasOlderHistory = session.hasOlderHistory;
      const prevTurnCount = session.turns.length;
      if (delta.reset) {
        if (session.turns.length > 0) {
          session.turns.splice(0, session.turns.length);
        }
      }

      // Step 5: Gap guard — never attempt out-of-bounds local patch; do a bounded reloadFull.
      const replaceFrom = delta.replace_from_turn_index;
      if (replaceFrom > session.turns.length) {
        this.reloadFull(session, { limit: this.currentTailLimit }, 'gap_recovery');
        return false;
      }

      // Step 6: In-place patch reusing OrbitStageTurnModel instances by turnKey + tail splice.
      const changedTurns = delta.changed_turns ?? [];
      for (let i = 0; i < changedTurns.length; i++) {
        const turnDto = changedTurns[i];
        const targetIdx = replaceFrom + i;
        let model = session.getTurnByKey(turnDto.key);
        if (model !== undefined) {
          model.patchFromDto(turnDto);
        } else {
          model = new OrbitStageTurnModel(turnDto);
          session.registerTurn(model);
        }
        if (targetIdx < session.turns.length) {
          if (session.turns[targetIdx] !== model) {
            session.turns[targetIdx] = model;
          }
        } else {
          session.turns.push(model);
        }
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
          (Date.now() - session.loadingOlderStartedAtMs) >= 10000;
        if (
          delta.reset === true ||
          !session.hasOlderRemoteHistory ||
          oldestAdvanced ||
          headPrepended ||
          (prevFirstTurnKey.length > 0 && nextFirstTurnKey !== prevFirstTurnKey) ||
          timedOut
        ) {
          session.loadingOlder = false;
          session.pendingOlderPrevOldestSeq = 0;
          session.pendingOlderPrevFirstKey = '';
          session.loadingOlderStartedAtMs = 0;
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
      for (let i = 0; i < session.turns.length; i++) {
        const turnModel = session.turns[i];
        turnModel.syncActiveTurnFlags(
          session.activeTurnKey.length > 0 && turnModel.turnKey === session.activeTurnKey
        );
      }
      const turnsChanged =
        delta.reset === true ||
        changedTurns.length > 0 ||
        session.turns.length !== prevTurnCount;
      if (
        turnsChanged ||
        prevActiveTurnKey !== session.activeTurnKey ||
        prevHasOlderHistory !== session.hasOlderHistory ||
        session.stageRows.length === 0
      ) {
        session.rebuildStageRows(true);
      }
      session.commitRevision += 1;

      if (this.activeSession !== null && this.activeSession.key === session.key) {
        this.syncActiveSessionMirrors(session);
      }
      if (this.appliedCallback !== null) {
        this.appliedCallback.onDeltaApplied(session, delta);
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
      const prepended: OrbitStageTurnModel[] = [];
      for (let i = 0; i < sliceDtos.length; i++) {
        const turnDto = sliceDtos[i];
        let model = session.getTurnByKey(turnDto.key);
        if (model !== undefined) {
          model.patchFromDto(turnDto);
        } else {
          model = new OrbitStageTurnModel(turnDto);
          session.registerTurn(model);
        }
        model.syncActiveTurnFlags(
          session.activeTurnKey.length > 0 && model.turnKey === session.activeTurnKey
        );
        prepended.push(model);
      }
      if (prepended.length > 0) {
        // Single atomic splice instead of N O(N) unshift() mutations.
        session.turns.splice(0, 0, ...prepended);
      }
      session.windowStartTurnIndex = start;
      session.hasOlderTurns = start > 0;
      session.hasOlderHistory = session.hasOlderTurns || session.hasOlderRemoteHistory;
      session.loadingOlder = false;
      if (prepended.length > 0) {
        session.applyIncrementalHeadPrependRows(prepended.length, [], true);
      } else {
        session.rebuildStageRows(true);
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
    generation: number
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
        session.applyPendingPermissions(delta.pending_permissions ?? []);
        session.applyPendingQuestions(delta.pending_questions ?? []);
        session.pendingPlanApproval = delta.pending_plan_approval ?? null;
        if (delta.session_turn_diffs !== undefined && delta.session_turn_diffs.length > 0) {
          session.sessionDiffs = delta.session_turn_diffs;
        }
        session.insights = delta.insights ?? null;
        session.auxRevision = incomingAuxRev;
      }

      const prevFirstTurnKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
      const prevActiveTurnKey = session.activeTurnKey;
      const prevHasOlderHistory = session.hasOlderHistory;
      const replaceHeadCount = Math.min(delta.replace_head_count, session.turns.length);
      const replacedHeadKeys: string[] = [];
      for (let i = 0; i < replaceHeadCount; i++) {
        replacedHeadKeys.push(session.turns[i].turnKey);
      }

      const prependedDtos = delta.prepended_turns ?? [];
      const prependedModels: OrbitStageTurnModel[] = [];
      for (let i = 0; i < prependedDtos.length; i++) {
        const turnDto = prependedDtos[i];
        let model = session.getTurnByKey(turnDto.key);
        if (model !== undefined) {
          model.patchFromDto(turnDto);
        } else {
          model = new OrbitStageTurnModel(turnDto);
          session.registerTurn(model);
        }
        prependedModels.push(model);
      }

      const shift = prependedModels.length - replaceHeadCount;
      if (prependedModels.length > 0 || replaceHeadCount > 0) {
        session.turns.splice(0, replaceHeadCount, ...prependedModels);
        if (shift !== 0) {
          // Shift non-reactive `plainTurnIndex` on preserved suffix turns with zero UI invalidation.
          for (let i = prependedModels.length; i < session.turns.length; i++) {
            session.turns[i].plainTurnIndex = i;
          }
        }
      }

      const tailDtos = delta.tail_changed_turns ?? [];
      if (tailDtos.length > 0) {
        const tailFrom = Math.min(delta.tail_replace_from_turn_index, session.turns.length);
        for (let i = 0; i < tailDtos.length; i++) {
          const turnDto = tailDtos[i];
          const targetIdx = tailFrom + i;
          let model = session.getTurnByKey(turnDto.key);
          if (model !== undefined) {
            model.patchFromDto(turnDto);
          } else {
            model = new OrbitStageTurnModel(turnDto);
            session.registerTurn(model);
          }
          if (targetIdx < session.turns.length) {
            if (session.turns[targetIdx] !== model) {
              session.turns[targetIdx] = model;
            }
          } else {
            session.turns.push(model);
          }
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
          (Date.now() - session.loadingOlderStartedAtMs) >= 10000;
        if (
          !session.hasOlderRemoteHistory ||
          oldestAdvanced ||
          headPrepended ||
          (prevFirstTurnKey.length > 0 && nextFirstTurnKey !== prevFirstTurnKey) ||
          timedOut
        ) {
          session.loadingOlder = false;
          session.pendingOlderPrevOldestSeq = 0;
          session.pendingOlderPrevFirstKey = '';
          session.loadingOlderStartedAtMs = 0;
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

      for (let i = 0; i < session.turns.length; i++) {
        const turnModel = session.turns[i];
        turnModel.syncActiveTurnFlags(
          session.activeTurnKey.length > 0 && turnModel.turnKey === session.activeTurnKey
        );
      }

      const activeKeyChanged = prevActiveTurnKey !== session.activeTurnKey;
      const olderFlagChanged = prevHasOlderHistory !== session.hasOlderHistory;
      if (prependedModels.length > 0 && session.stageRows.length > 0) {
        // Always apply the suffix-preserving head splice first so any concurrent live tail update
        // below preserves the entire head & visible viewport prefix in `reconcileStageRowsInPlace`.
        session.applyIncrementalHeadPrependRows(prependedModels.length, replacedHeadKeys, true);
        if (tailDtos.length > 0 || activeKeyChanged) {
          session.rebuildStageRows(true);
        }
      } else if (
        prependedModels.length > 0 ||
        replaceHeadCount > 0 ||
        tailDtos.length > 0 ||
        activeKeyChanged ||
        olderFlagChanged ||
        session.stageRows.length === 0
      ) {
        session.rebuildStageRows(true);
      }
      session.commitRevision += 1;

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
        this.appliedCallback.onDeltaApplied(session, compatDelta);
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
        (Date.now() - session.loadingOlderStartedAtMs) >= 10000
      ) {
        session.loadingOlder = false;
        session.pendingOlderPrevOldestSeq = 0;
        session.pendingOlderPrevFirstKey = '';
        session.loadingOlderStartedAtMs = 0;
      } else {
        return 0;
      }
    }
    if (session.windowStartTurnIndex > 0) {
      const reqGen = session.generation;
      session.loadingOlder = true;
      session.loadingOlderStartedAtMs = Date.now();
      try {
        const start = Math.max(0, session.windowStartTurnIndex - ORBIT_STAGE_OLDER_PAGE_SIZE);
        const count = session.windowStartTurnIndex - start;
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
        if (reqGen !== session.generation) {
          session.loadingOlder = false;
          session.loadingOlderStartedAtMs = 0;
          return 0;
        }
        session.loadingOlderStartedAtMs = 0;
        const sliceDtos = JSON.parse(rawJson) as StageTurnDto[];
        return this.applyPrependedTurnSlice(session, sliceDtos, start);
      } catch (err) {
        session.loadingOlder = false;
        session.loadingOlderStartedAtMs = 0;
        orbitLogWarn('OrbitStageStore', 'agentStageTurnsSliceJsonAsync failed', err as Object);
        return 0;
      }
    }

    if (session.hasOlderRemoteHistory) {
      const reqGen = session.generation;
      session.loadingOlder = true;
      session.pendingOlderPrevOldestSeq = session.oldestLoadedSeq;
      session.pendingOlderPrevFirstKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
      session.loadingOlderStartedAtMs = Date.now();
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
          session.loadingOlder = false;
          session.pendingOlderPrevOldestSeq = 0;
          session.pendingOlderPrevFirstKey = '';
          session.loadingOlderStartedAtMs = 0;
          return 0;
        }
        if (!requested) {
          session.loadingOlder = false;
          session.pendingOlderPrevOldestSeq = 0;
          session.pendingOlderPrevFirstKey = '';
          session.loadingOlderStartedAtMs = 0;
          if (session.oldestLoadedSeq <= 1) {
            session.hasOlderRemoteHistory = false;
            session.hasOlderHistory = session.hasOlderTurns;
          }
        }
      } catch (err) {
        session.loadingOlder = false;
        session.pendingOlderPrevOldestSeq = 0;
        session.pendingOlderPrevFirstKey = '';
        session.loadingOlderStartedAtMs = 0;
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
        (Date.now() - session.loadingOlderStartedAtMs) >= 10000
      ) {
        session.loadingOlder = false;
        session.pendingOlderPrevOldestSeq = 0;
        session.pendingOlderPrevFirstKey = '';
        session.loadingOlderStartedAtMs = 0;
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
          session.loadingOlder = false;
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
        session.loadingOlder = false;
        orbitLogWarn('OrbitStageStore', 'agentStageTurnsSliceJson failed', err as Object);
        return 0;
      }
    }

    if (session.hasOlderRemoteHistory) {
      session.loadingOlder = true;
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
          session.loadingOlder = false;
          session.pendingOlderPrevOldestSeq = 0;
          session.pendingOlderPrevFirstKey = '';
          session.loadingOlderStartedAtMs = 0;
          if (session.oldestLoadedSeq <= 1) {
            session.hasOlderRemoteHistory = false;
            session.hasOlderHistory = session.hasOlderTurns;
          }
        }
      } catch (err) {
        session.loadingOlder = false;
        session.pendingOlderPrevOldestSeq = 0;
        session.pendingOlderPrevFirstKey = '';
        session.loadingOlderStartedAtMs = 0;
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
    reason: OrbitStageFetchReason
  ): Promise<boolean> {
    if (this.bridge === null) {
      return false;
    }
    if (!forceFull && this.inFlightGenByKey.has(session.key)) {
      this.pendingRefetchByKey.add(session.key);
      const existingPromise = this.inFlightPromiseByKey.get(session.key);
      if (existingPromise !== undefined) {
        return await existingPromise;
      }
      return false;
    }

    const reqGeneration = session.generation;
    const sinceRevision = forceFull ? 0 : session.revision;
    const boundedLimit = limit > 0 ? limit : this.currentTailLimit;
    // Desktop-parity window preservation:
    // - On initial load (`sinceRevision === 0`) or explicit full reload, cap to the tail window.
    // - Once the user has scrolled all the way to local index 0 (e.g. awaiting remote
    //   `TimelineHistoryPage` or reading earlier turns), pass `turn_limit: null` so a prepend
    //   reset returns all `[0..total]` turns without discarding the older turns the user is reading.
    // - While reading an expanded local tail slice (`windowStartTurnIndex > 0`), grow `turn_limit`
    //   to cover the currently expanded turn count so incremental deltas never shrink the window.
    const preserveFullLoadedHistory =
      !forceFull &&
      session.revision > 0 &&
      (session.windowStartTurnIndex === 0 || session.loadingOlder);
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
      since_aux_revision: (forceFull || session.revision === 0) ? null : session.auxRevision,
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
    const canTryPrependDelta =
      !forceFull &&
      session.revision > 0 &&
      session.windowStartTurnIndex === 0 &&
      session.turns.length > 0 &&
      this.bridge.agentStagePrependDeltaJsonAsync !== undefined;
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
            since_aux_revision: session.auxRevision,
            known_first_turn_key: session.turns[0].turnKey,
            known_second_turn_key: session.turns.length > 1 ? session.turns[1].turnKey : '',
            known_tail_turn_key: session.turns[session.turns.length - 1].turnKey,
            known_turn_count: session.turns.length,
            known_latest_seq: session.latestSeq,
            omit_session_diffs: true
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
            return this.applyPrependDelta(session, prependDelta, reqGeneration);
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
        return this.applyDelta(session, delta, reqGeneration);
      } catch (err) {
        orbitLogWarn('OrbitStageStore', 'agentStageDeltaByRequestJsonAsync failed', err as Object);
        return false;
      } finally {
        if (this.inFlightGenByKey.get(session.key) === reqGeneration) {
          this.inFlightGenByKey.delete(session.key);
          this.inFlightPromiseByKey.delete(session.key);
        }
        if (this.pendingRefetchByKey.has(session.key) && !this.inFlightGenByKey.has(session.key)) {
          this.pendingRefetchByKey.delete(session.key);
          if (this.sessionByKey.has(session.key) && reqGeneration === session.generation) {
            this.fetchIncremental(session, boundedLimit).catch((err: Object) => {
              orbitLogWarn('OrbitStageStore', 'Coalesced stage refetch failed', err);
            });
          }
        }
      }
    })();
    this.inFlightPromiseByKey.set(session.key, runPromise);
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
      this.sessionByKey.delete(oldestKey);
    }
  }
}
