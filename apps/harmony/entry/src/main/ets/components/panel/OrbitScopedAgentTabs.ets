import {
  AgentCardDto,
  BriefingDecisionDto,
  BriefingWorkerDto,
  PersonalAgentBriefingDto,
  ProviderSubagentDescriptorDto,
  StageTurnDto,
  formatProviderLabel,
  nonBlankPath
} from '../../model/OrbitTypes';
import {
  mapAgentCardToListStatus,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveAgentListStatusResource,
  resolveCompactAgentModelLabel
} from '../../model/OrbitAgentDisplayModel';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  OrbitSidePanelTab,
  encodeSidePanelKeyTuple
} from '../../model/stores/OrbitSidePanelStore';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitInputModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitInputSubhead,
  orbitInteractiveRowBg,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitHeaderIconButton,
  OrbitIcon,
  OrbitSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard
} from '../common/OrbitCommonControls';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import { PlanReviewCard } from '../stage/PlanReviewCard';
import {
  ActiveTurnAgentStatusInput,
  hasStreamingAssistantMessage,
  resolveActiveTurnKeyFromState
} from '../stage/StageFoldLogic';
import { StageScopedRowsList } from '../stage/StageRowViews';
import { StickyDecisionDock } from '../stage/StickyDecisionDock';

const SCOPED_STEER_INPUT_MOD: OrbitInputModifier = orbitInputSubhead(
  ORBIT_COLOR.fgPrimary,
  ORBIT_COLOR.fgMuted,
  ORBIT_COLOR.recessed
);

function computeScopedGateMaxCardHeightVp(
  windowHeightVp: number,
  safeTopVp: number,
  safeBottomVp: number,
  keyboardHeightVp: number,
  compactSheetMode: boolean,
  hasInlineComposer: boolean
): number {
  const safeWinH = Number.isFinite(windowHeightVp) && windowHeightVp > 0 ? windowHeightVp : 844;
  const safeTop = Math.max(0, safeTopVp);
  const safeBottom = Math.max(0, safeBottomVp);
  const kbH = Math.max(0, keyboardHeightVp);
  // SheetSize.LARGE occupies ~88% of (windowHeight - safeTop) with drag bar + sheet header (~72vp).
  // Inline split panel spans windowHeight - safeTop minus top bar & panel tab bar (~44vp).
  const surfaceH = compactSheetMode
    ? Math.max(280, Math.floor((safeWinH - safeTop) * 0.88) - 72)
    : Math.max(280, Math.floor(safeWinH - safeTop - OrbitTokens.TOP_BAR_HEIGHT - 44));
  const tabHeaderReserve = compactSheetMode ? 44 : 56;
  const composerReserve = hasInlineComposer ? 56 : 0;
  const bottomInset = kbH > 0 ? OrbitTokens.SPACE_SM : Math.max(OrbitTokens.SPACE_MD, safeBottom);
  const minTimelineReserve = kbH > 0 ? 88 : 140;
  const available = surfaceH - tabHeaderReserve - composerReserve - bottomInset - kbH - minTimelineReserve;
  const maxShare = Math.floor(surfaceH * (kbH > 0 ? 0.52 : 0.62));
  return Math.max(120, Math.min(460, Math.min(maxShare, available)));
}

interface ScopedBriefingListItem {
  readonly key: string;
  readonly kind: string; // 'decision' | 'workers_header' | 'worker'
  readonly decision: BriefingDecisionDto | null;
  readonly worker: BriefingWorkerDto | null;
  readonly workersCount: number;
  readonly isFirstSection: boolean;
}

function hasProviderTurnContent(turns: StageTurnDto[]): boolean {
  for (let i = 0; i < turns.length; i++) {
    const turn = turns[i];
    if (
      turn.live_segments.length > 0 ||
      turn.folded_steps.length > 0 ||
      turn.terminal_reply !== null ||
      (turn.agent_message !== undefined && turn.agent_message !== null) ||
      turn.notices.length > 0 ||
      (turn.compactions !== undefined && turn.compactions.length > 0) ||
      turn.turn_diffs.length > 0
    ) {
      return true;
    }
  }
  return false;
}

function isProjectedProviderPromptOnly(turns: StageTurnDto[], providerSubagentId: string): boolean {
  if (turns.length !== 1 || hasProviderTurnContent(turns)) {
    return false;
  }
  const prompt = turns[0].user_prompt;
  return (
    prompt !== null &&
    prompt.item_type === 'user_prompt' &&
    prompt.seq === 0 &&
    prompt.message_id === `sub_prompt_${providerSubagentId}`
  );
}

function mapProviderSubagentStatus(rawStatus: string): string {
  const s = rawStatus.trim().toLowerCase();
  if (s === 'running' || s === 'working' || s === 'streaming' || s === 'initializing') {
    return 'running';
  }
  if (s === 'completed' || s === 'done' || s === 'succeeded') {
    return 'completed';
  }
  if (s === 'canceled' || s === 'cancelled' || s === 'stopped') {
    return 'canceled';
  }
  if (s === 'failed' || s === 'error' || s === 'denied') {
    return 'failed';
  }
  return 'idle';
}

function resolveFriendlyHostLabel(store: OrbitHarmonyStore, hostId: string): string {
  const clean = hostId.trim();
  if (clean.length === 0) {
    return '';
  }
  const hosts = store.hosts;
  for (let i = 0; i < hosts.length; i++) {
    if (hosts[i].host_id === clean) {
      const name = hosts[i].display_name.trim();
      if (name.length > 0) {
        return name;
      }
    }
  }
  return clean;
}

function syncManagedSessionActiveTurn(
  session: OrbitStageSession | null,
  agentCard: AgentCardDto | null
): void {
  if (session === null) {
    return;
  }
  const turns = session.turns;
  if (turns.length === 0) {
    session.updateActiveTurnKeyFromAgent('', true);
    return;
  }
  const lastTurn = turns[turns.length - 1];
  const agent = agentCard ?? session.agent;
  let agentInput: ActiveTurnAgentStatusInput | null = null;
  if (agent !== null) {
    agentInput = {
      isRunning: agent.is_running,
      statusState: agent.status.state,
      statusLabel: agent.status_label,
      hasBackgroundTasks: agent.has_background_tasks,
      isAwaitingPermission: agent.is_awaiting_permission,
      hasPendingPermissions: session.pendingPermissions.length > 0,
      hasPendingQuestions: session.pendingQuestions.length > 0
    };
  }
  const nextActiveKey = resolveActiveTurnKeyFromState(
    lastTurn.turnKey,
    agentInput,
    lastTurn.hasActiveItem,
    hasStreamingAssistantMessage(lastTurn)
  );
  session.updateActiveTurnKeyFromAgent(nextActiveKey, true);
}

/**
 * Individual Subagent inspector tab (`kind === 'subagent'` and not a Crew overview tab).
 * Strictly isolated by target identity (`scopeKey`, `tabId`, `hostId`, `childAgentId`, `providerSubagentId`)
 * and 100% aligned with Desktop `SubagentTab`:
 * - Reuses the exact main-Stage flattened `OrbitStageRow` + `StageRowItemView` renderer via `StageScopedRowsList`
 *   for BOTH managed child subagents AND provider-native subagents (`provider_subagent_turns_json`).
 * - Surfaces Desktop-parity semantic context header (provider/model/effort, worktree/host chips, live status),
 *   scoped `PlanReviewCard` + `StickyDecisionDock`, and inline Steer bar for managed subagents.
 */
@ComponentV2
export struct OrbitScopedSubagentTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private boundSession: OrbitStageSession | null = null;
  @Local private providerSession: OrbitStageSession = new OrbitStageSession('', '');
  @Local private providerEmptyPrompt: string = '';
  @Local private steerText: string = '';
  @Local private currentTargetKey: string = '';

  private loadSeq: number = 0;
  private lastTargetKey: string = '';
  private pinnedSessionKey: string = '';
  private lastProviderTurnsJson: string = '';
  private lastProviderDescriptorFp: string = '';
  private lastProviderSubRev: number = -1;
  private didRetryEmptyProviderSub: boolean = false;
  private isAlive: boolean = false;
  private activeRunningTickKey: string = '';
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  aboutToAppear(): void {
    this.isAlive = true;
    this.rebindToCurrentTarget();
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.clearRunningTickRegistration();
    this.store.shellStore.setTextInputFocused(false);
    this.unpinBoundSession();
  }

  private clearRunningTickRegistration(): void {
    if (this.activeRunningTickKey.length > 0) {
      this.store.setScopedRunningTickActive(this.activeRunningTickKey, false);
      this.activeRunningTickKey = '';
    }
  }

  private syncRunningTickRegistration(): void {
    if (!this.isAlive) {
      this.clearRunningTickRegistration();
      return;
    }
    const nextKey = this.currentTargetKey.trim().length > 0
      ? `subagent_tab:${this.currentTargetKey}`
      : '';
    const isRunning = this.resolvedStatus === 'running';
    if (this.activeRunningTickKey.length > 0 && this.activeRunningTickKey !== nextKey) {
      this.store.setScopedRunningTickActive(this.activeRunningTickKey, false);
      this.activeRunningTickKey = '';
    }
    if (nextKey.length === 0) {
      return;
    }
    this.store.setScopedRunningTickActive(nextKey, isRunning);
    this.activeRunningTickKey = isRunning ? nextKey : '';
  }

  @Monitor('resolvedStatus', 'currentTargetKey')
  onRunningTickChanged(_mon: IMonitor): void {
    this.syncRunningTickRegistration();
  }

  private unpinBoundSession(): void {
    if (this.pinnedSessionKey.length > 0) {
      this.store.stageStore.unpinSession(this.pinnedSessionKey);
      this.pinnedSessionKey = '';
    }
  }

  @Monitor('tab', 'scopeKey')
  onTargetChanged(_mon: IMonitor): void {
    const nextKey = this.computeTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.rebindToCurrentTarget();
    }
  }

  @Monitor('store.providerSubagentResyncRevision')
  onProviderResyncRequested(_mon: IMonitor): void {
    if (this.effectiveChildAgentId === null && this.effectiveProviderSubagentId !== null) {
      this.lastProviderTurnsJson = '';
      this.didRetryEmptyProviderSub = false;
      this.reloadProviderTurns(true);
    }
  }

  @Monitor('store.providerSubagentRevision', 'fleetStore.hostDetailRevision')
  onSubagentStateChanged(_mon: IMonitor): void {
    if (this.boundSession !== null) {
      syncManagedSessionActiveTurn(this.boundSession, this.childAgentCard);
      return;
    }
    if (this.effectiveChildAgentId === null && this.effectiveProviderSubagentId !== null) {
      const descFp = this.providerDescriptorFingerprint;
      const subRev = this.store.providerSubagentRevision;
      if (descFp === this.lastProviderDescriptorFp && subRev === this.lastProviderSubRev) {
        return;
      }
      this.lastProviderDescriptorFp = descFp;
      this.lastProviderSubRev = subRev;
      this.reloadProviderTurns(false);
    }
  }

  @Computed
  get boundSessionCommitKey(): string {
    if (this.boundSession === null) {
      return '';
    }
    return `${this.boundSession.key}:${this.boundSession.commitRevision}`;
  }

  @Monitor('boundSessionCommitKey')
  onBoundSessionCommitted(_mon: IMonitor): void {
    if (this.boundSession !== null) {
      syncManagedSessionActiveTurn(this.boundSession, this.childAgentCard);
    }
  }

  private get effectiveChildAgentId(): string | null {
    if (this.tab.childAgentId !== undefined && this.tab.childAgentId !== null && this.tab.childAgentId.trim().length > 0) {
      return this.tab.childAgentId.trim();
    }
    if (
      (this.tab.providerSubagentId === undefined || this.tab.providerSubagentId === null || this.tab.providerSubagentId.trim().length === 0) &&
      this.tab.agentId !== null &&
      this.tab.agentId.trim().length > 0
    ) {
      return this.tab.agentId.trim();
    }
    return null;
  }

  private get effectiveProviderSubagentId(): string | null {
    if (
      this.tab.providerSubagentId !== undefined &&
      this.tab.providerSubagentId !== null &&
      this.tab.providerSubagentId.trim().length > 0
    ) {
      return this.tab.providerSubagentId.trim();
    }
    return null;
  }

  private get directParentHostId(): string {
    if (
      this.tab.directParentHostId !== undefined &&
      this.tab.directParentHostId !== null &&
      this.tab.directParentHostId.trim().length > 0
    ) {
      return this.tab.directParentHostId.trim();
    }
    if (this.tab.parentHostId !== null && this.tab.parentHostId.trim().length > 0) {
      return this.tab.parentHostId.trim();
    }
    return this.tab.hostId.trim();
  }

  private get directParentAgentId(): string {
    if (
      this.tab.directParentAgentId !== undefined &&
      this.tab.directParentAgentId !== null &&
      this.tab.directParentAgentId.trim().length > 0
    ) {
      return this.tab.directParentAgentId.trim();
    }
    if (this.tab.parentAgentId !== undefined && this.tab.parentAgentId !== null && this.tab.parentAgentId.trim().length > 0) {
      return this.tab.parentAgentId.trim();
    }
    return '';
  }

  private get effectiveHostId(): string {
    if (this.effectiveChildAgentId !== null) {
      return this.tab.hostId.trim();
    }
    return this.directParentHostId.length > 0 ? this.directParentHostId : this.tab.hostId.trim();
  }

  private get effectiveAgentId(): string {
    return this.effectiveChildAgentId ?? this.effectiveProviderSubagentId ?? this.directParentAgentId;
  }

  private get childAgentCard(): AgentCardDto | null {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return null;
    }
    const childId = this.effectiveChildAgentId;
    if (childId === null || this.tab.hostId.trim().length === 0) {
      return null;
    }
    return this.store.findAgentCardOnHost(this.tab.hostId.trim(), childId) ?? this.boundSession?.agent ?? null;
  }

  private get parentAgentCard(): AgentCardDto | null {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0 || this.directParentHostId.length === 0 || this.directParentAgentId.length === 0) {
      return null;
    }
    return this.store.findAgentCardOnHost(this.directParentHostId, this.directParentAgentId);
  }

  @Computed
  get providerDescriptor(): ProviderSubagentDescriptorDto | null {
    const _rev = this.fleetStore.hostDetailRevision + this.store.providerSubagentRevision;
    if (_rev < 0) {
      return null;
    }
    const provId = this.effectiveProviderSubagentId;
    if (provId === null || this.directParentHostId.length === 0 || this.directParentAgentId.length === 0) {
      return null;
    }
    const detail = this.store.getScopedHostDetail(this.directParentHostId);
    const map = detail !== null ? detail.provider_subagents : undefined;
    const list = map !== undefined && map !== null ? map[this.directParentAgentId] : undefined;
    if (list === undefined || list === null) {
      return null;
    }
    for (let i = 0; i < list.length; i++) {
      if (list[i].subagent_id === provId) {
        return list[i];
      }
    }
    return null;
  }

  @Computed
  get providerDescriptorFingerprint(): string {
    const prov = this.providerDescriptor;
    if (prov === null) {
      return '';
    }
    return `${prov.status}|${prov.updated_at}|${prov.model ?? ''}`;
  }

  @Computed
  get effectiveScopedCwd(): string {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return '';
    }
    const tabCwd = nonBlankPath(this.tab.cwd);
    if (tabCwd.length > 0) {
      return tabCwd;
    }
    if (this.boundSession !== null && this.boundSession.agent !== null) {
      const sessCwd = nonBlankPath(this.boundSession.agent.cwd);
      if (sessCwd.length > 0) {
        return sessCwd;
      }
    }
    const childCard = this.childAgentCard;
    if (childCard !== null && nonBlankPath(childCard.cwd).length > 0) {
      return nonBlankPath(childCard.cwd);
    }
    const parentCard = this.parentAgentCard;
    if (parentCard !== null && nonBlankPath(parentCard.cwd).length > 0) {
      return nonBlankPath(parentCard.cwd);
    }
    return '';
  }

  @Computed
  get resolvedStatus(): string {
    const _rev = this.fleetStore.hostDetailRevision + this.store.providerSubagentRevision;
    if (_rev < 0) {
      return 'idle';
    }
    const child = this.childAgentCard;
    if (child !== null) {
      return mapAgentCardToListStatus(child);
    }
    const prov = this.providerDescriptor;
    if (prov !== null) {
      return mapProviderSubagentStatus(prov.status);
    }
    return 'idle';
  }

  @Computed
  get effectiveProvider(): string {
    const child = this.childAgentCard;
    if (child !== null && child.provider.trim().length > 0) {
      return child.provider.trim();
    }
    const parent = this.parentAgentCard;
    if (parent !== null && parent.provider.trim().length > 0) {
      return parent.provider.trim();
    }
    return '';
  }

  @Computed
  get runtimeMetaSummary(): string {
    const _rev = this.fleetStore.hostDetailRevision + this.store.providerSubagentRevision;
    if (_rev < 0) {
      return '';
    }
    const child = this.childAgentCard;
    const hostDetail = this.store.getScopedHostDetail(this.effectiveHostId)
      ?? this.store.getScopedHostDetail(this.directParentHostId);
    const catalogs = hostDetail?.provider_catalogs ?? [];
    if (child !== null) {
      const agentLabel = resolveAgentFallbackLabel(child);
      const modelLabel = resolveCompactAgentModelLabel(child, catalogs);
      const effortLabel = resolveAgentEffortDisplay(child);
      const modelWithEffort = modelLabel.length > 0 && effortLabel.length > 0
        ? `${modelLabel} ${effortLabel}`
        : (modelLabel.length > 0 ? modelLabel : effortLabel);
      if (agentLabel.length > 0 && modelWithEffort.length > 0) {
        return `${agentLabel} · ${modelWithEffort}`;
      }
      return modelWithEffort.length > 0 ? modelWithEffort : agentLabel;
    }
    const providerLabel = this.effectiveProvider.length > 0
      ? formatProviderLabel(this.effectiveProvider)
      : '';
    const provModel = (this.providerDescriptor?.model ?? '').trim();
    if (providerLabel.length > 0 && provModel.length > 0) {
      return `${providerLabel} · ${provModel}`;
    }
    return provModel.length > 0 ? provModel : providerLabel;
  }

  @Computed
  get worktreeBranch(): string {
    const branch = this.childAgentCard?.worktree_branch ?? null;
    return branch !== null && branch.trim().length > 0 ? branch.trim() : '';
  }

  @Computed
  get remoteHostBadge(): string {
    const childHost = this.tab.hostId.trim();
    const parentHost = this.directParentHostId;
    if (childHost.length > 0 && parentHost.length > 0 && childHost !== parentHost) {
      return resolveFriendlyHostLabel(this.store, childHost);
    }
    return '';
  }

  @Computed
  get canFocusInMainStage(): boolean {
    const child = this.childAgentCard;
    if (child === null || this.effectiveChildAgentId === null || this.tab.hostId.trim().length === 0) {
      return false;
    }
    const hasParent = child.parent_agent_id !== undefined &&
      child.parent_agent_id !== null &&
      child.parent_agent_id.trim().length > 0;
    if (hasParent) {
      return false;
    }
    return !(this.store.selectedHostId === this.tab.hostId.trim() && this.store.selectedAgentId === child.agent_id);
  }

  @Computed
  get activeSessionForDisplay(): OrbitStageSession {
    if (this.boundSession !== null) {
      return this.boundSession;
    }
    return this.providerSession;
  }

  @Computed
  get hasDisplayRows(): boolean {
    const session = this.activeSessionForDisplay;
    const _rev = session.commitRevision;
    return _rev >= 0 && session.stageRows.length > 0;
  }

  @Computed
  get isSubagentTimelineLoading(): boolean {
    if (this.resolvedStatus === 'running') {
      return true;
    }
    if (this.boundSession !== null) {
      return this.boundSession.revision === 0;
    }
    return false;
  }

  private scopedGateMaxCardHeightVp(hasInlineComposer: boolean): number {
    return computeScopedGateMaxCardHeightVp(
      this.store.windowHeightVp,
      this.store.safeTopVp,
      this.store.safeBottomVp,
      this.store.keyboardHeightVp,
      this.compactSheetMode,
      hasInlineComposer
    );
  }

  private computeTargetKey(): string {
    return encodeSidePanelKeyTuple([
      'subagent',
      this.scopeKey,
      this.tab.tabId,
      this.tab.hostId,
      this.effectiveChildAgentId ?? '',
      this.effectiveProviderSubagentId ?? '',
      this.directParentHostId,
      this.directParentAgentId
    ]);
  }

  private rebindToCurrentTarget(): void {
    // Always increment generation FIRST and clear transient input/content before any early return (P1-1).
    this.loadSeq += 1;
    this.unpinBoundSession();
    const nextTargetKey = this.computeTargetKey();
    this.lastTargetKey = nextTargetKey;
    this.currentTargetKey = nextTargetKey;
    if (this.steerText.length > 0) {
      this.store.shellStore.setTextInputFocused(false);
    }
    this.steerText = '';
    this.boundSession = null;
    this.providerEmptyPrompt = '';
    this.lastProviderTurnsJson = '';
    this.lastProviderDescriptorFp = this.providerDescriptorFingerprint;
    this.lastProviderSubRev = this.store.providerSubagentRevision;
    this.didRetryEmptyProviderSub = false;
    this.providerSession = new OrbitStageSession(
      this.effectiveHostId,
      this.effectiveProviderSubagentId ?? ''
    );

    const childId = this.effectiveChildAgentId;
    if (childId !== null && this.tab.hostId.trim().length > 0) {
      const bound = this.store.bindScopedManagedSession(this.tab.hostId.trim(), childId);
      this.boundSession = bound;
      if (bound !== null) {
        this.pinnedSessionKey = bound.key;
        this.store.stageStore.pinSession(bound.key);
      }
      syncManagedSessionActiveTurn(this.boundSession, this.childAgentCard);
    } else if (this.effectiveProviderSubagentId !== null) {
      this.reloadProviderTurns(true);
    }
    this.syncRunningTickRegistration();
  }

  private reloadProviderTurns(subscribe: boolean): void {
    const provId = this.effectiveProviderSubagentId;
    if (provId === null || this.directParentHostId.length === 0 || this.directParentAgentId.length === 0) {
      this.providerSession.clearTurnsAndIndex();
      this.providerEmptyPrompt = '';
      this.lastProviderTurnsJson = '';
      return;
    }
    const rawJson = this.store.loadScopedProviderSubagentTurnsJson(
      this.directParentHostId,
      this.directParentAgentId,
      provId,
      null,
      subscribe
    );
    const isRunning = this.resolvedStatus === 'running';
    const fingerprint = `${isRunning ? '1' : '0'}:${rawJson}`;
    if (!subscribe && fingerprint === this.lastProviderTurnsJson) {
      return;
    }
    let turns: StageTurnDto[] = [];
    try {
      const parsed = JSON.parse(rawJson) as StageTurnDto[];
      turns = Array.isArray(parsed) ? parsed : [];
    } catch (_err) {
      turns = [];
    }
    // Preserve already-rendered transcript across a transient Core LRU cache miss, retrying subscribe once
    // (mirrors Desktop `subagent-tab.tsx`).
    if (turns.length === 0 && (this.providerSession.turns.length > 0 || this.providerEmptyPrompt.length > 0)) {
      if (!subscribe && !this.didRetryEmptyProviderSub) {
        this.didRetryEmptyProviderSub = true;
        this.store.loadScopedProviderSubagentTurnsJson(
          this.directParentHostId,
          this.directParentAgentId,
          provId,
          null,
          true
        );
      }
      return;
    }
    if (turns.length > 0) {
      this.didRetryEmptyProviderSub = false;
    }
    this.lastProviderTurnsJson = fingerprint;
    if (isProjectedProviderPromptOnly(turns, provId)) {
      const syntheticText = (turns[0].user_prompt?.text ?? '').trim();
      this.providerEmptyPrompt = syntheticText;
      this.providerSession.applyTurnsSnapshot([], false, false);
      return;
    }
    this.providerEmptyPrompt = '';
    this.providerSession.applyTurnsSnapshot(turns, isRunning, false);
  }

  @Computed
  get parentFallbackSession(): OrbitStageSession | null {
    if (
      this.boundSession !== null ||
      this.effectiveProviderSubagentId === null ||
      this.directParentHostId.length === 0 ||
      this.directParentAgentId.length === 0
    ) {
      return null;
    }
    if (this.resolvedStatus !== 'running' && this.resolvedStatus !== 'awaiting_permission') {
      return null;
    }
    const _aux = this.store.stageStore.activeAuxRevision;
    if (_aux < 0) {
      return null;
    }
    return this.store.stageStore.getSession(this.directParentHostId, this.directParentAgentId);
  }

  private manualRefresh(): void {
    if (this.boundSession !== null) {
      this.store.stageStore.fetchIncremental(this.boundSession, 24).catch((_err: Object): void => {
        // Handled by OrbitStageStore
      });
    } else if (this.effectiveProviderSubagentId !== null) {
      this.reloadProviderTurns(true);
    }
  }

  private submitSteer(): void {
    const childId = this.effectiveChildAgentId;
    const targetHost = this.tab.hostId.trim();
    const clean = this.steerText.trim();
    if (childId === null || clean.length === 0 || targetHost.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.shellStore.setTextInputFocused(false);
    if (this.store.steerScopedAgent(targetHost, childId, clean)) {
      this.steerText = '';
    }
  }

  private statusDotColor(status: string): ResourceColor {
    if (status === 'awaiting_permission') {
      return ORBIT_COLOR.statusWarning;
    }
    if (status === 'failed') {
      return ORBIT_COLOR.statusDanger;
    }
    if (status === 'running') {
      return ORBIT_COLOR.statusDirect;
    }
    return ORBIT_COLOR.fgMuted;
  }

  private statusTextColor(status: string): ResourceColor {
    if (status === 'awaiting_permission') {
      return ORBIT_COLOR.statusWarning;
    }
    if (status === 'failed') {
      return ORBIT_COLOR.statusDanger;
    }
    if (status === 'running') {
      return ORBIT_COLOR.fgSecondary;
    }
    return ORBIT_COLOR.fgMuted;
  }

  build() {
    Column({ space: 0 }) {
      // Desktop-parity semantic context header (`subagent-context-header`)
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (!this.compactSheetMode) {
            Text(this.tab.title)
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Row({ space: OrbitTokens.SPACE_XS }) {
            if (this.effectiveProvider.length > 0) {
              OrbitProviderBrandIcon({
                provider: this.effectiveProvider,
                iconSize: 12
              })
                .flexShrink(0)
            }
            if (this.runtimeMetaSummary.length > 0) {
              Text(this.runtimeMetaSummary)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ minWidth: 48 })
                .flexShrink(1)
            }
            if (this.worktreeBranch.length > 0) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                OrbitIcon({
                  icon: $r('app.media.ic_lucide_git_branch'),
                  iconSize: 10,
                  iconColor: ORBIT_COLOR.fgMuted
                })
                  .flexShrink(0)
                Text(this.worktreeBranch)
                  .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .ellipsisMode(EllipsisMode.CENTER)
                  .constraintSize({ maxWidth: 96 })
                  .flexShrink(1)
              }
              .padding({
                left: OrbitTokens.SPACE_XS,
                right: OrbitTokens.SPACE_XS,
                top: OrbitTokens.SPACE_MICRO,
                bottom: OrbitTokens.SPACE_MICRO
              })
              .borderRadius(OrbitTokens.RADIUS_XS)
              .backgroundColor(ORBIT_COLOR.recessed)
              .alignItems(VerticalAlign.Center)
              .flexShrink(1)
            }
            if (this.remoteHostBadge.length > 0) {
              Text(this.remoteHostBadge)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .ellipsisMode(EllipsisMode.CENTER)
                .constraintSize({ maxWidth: 96 })
                .padding({
                  left: OrbitTokens.SPACE_XS,
                  right: OrbitTokens.SPACE_XS,
                  top: OrbitTokens.SPACE_MICRO,
                  bottom: OrbitTokens.SPACE_MICRO
                })
                .borderRadius(OrbitTokens.RADIUS_XS)
                .backgroundColor(ORBIT_COLOR.recessed)
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                .flexShrink(1)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .clip(true)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .clip(true)

        Row({ space: OrbitTokens.SPACE_XS }) {
          if (
            this.resolvedStatus === 'running' ||
            this.resolvedStatus === 'awaiting_permission' ||
            this.resolvedStatus === 'failed'
          ) {
            Row()
              .width(OrbitTokens.DOT_SIZE)
              .height(OrbitTokens.DOT_SIZE)
              .borderRadius(3)
              .backgroundColor(this.statusDotColor(this.resolvedStatus))
              .flexShrink(0)
          }
          Text(resolveAgentListStatusResource(this.resolvedStatus))
            .attributeModifier(
              orbitTextMeta(
                this.statusTextColor(this.resolvedStatus),
                this.resolvedStatus === 'awaiting_permission' ? FontWeight.Medium : FontWeight.Normal
              )
            )
            .maxLines(1)
            .flexShrink(0)
        }
        .alignItems(VerticalAlign.Center)
        .flexShrink(0)

        if (this.canFocusInMainStage && this.effectiveChildAgentId !== null) {
          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.arrow_up_right'),
            iconSize: 16,
            iconColor: ORBIT_COLOR.iconPrimary,
            accessibilityLabel: $r('app.string.overview_focusSession'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            useImmersiveMaterial: false,
            showFallbackBorder: false,
            onAction: (): void => {
              if (this.effectiveChildAgentId !== null && this.tab.hostId.trim().length > 0) {
                this.store.openSessionFromDeepLink(this.tab.hostId.trim(), this.effectiveChildAgentId, '');
              }
            }
          })
            .flexShrink(0)
        }

        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.arrow_clockwise'),
          iconSize: 16,
          iconColor: ORBIT_COLOR.iconPrimary,
          accessibilityLabel: $r('app.string.subagent_refresh_a11y'),
          buttonSize: OrbitTokens.HIT_COMPACT,
          useImmersiveMaterial: false,
          showFallbackBorder: false,
          onAction: (): void => {
            this.manualRefresh();
          }
        })
          .flexShrink(0)
      }
      .width('100%')
      .padding({
        left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        top: this.compactSheetMode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM,
        bottom: this.compactSheetMode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .width('100%')

      // Unified Main-Stage Conversation Stream (identical StageRowItemView across main & subagents)
      if (!this.hasDisplayRows) {
        if (this.providerEmptyPrompt.length > 0) {
          Scroll() {
            Column() {
              Text(this.providerEmptyPrompt)
                .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
                .wordBreak(WordBreak.BREAK_WORD)
                .copyOption(CopyOptions.LocalDevice)
                .width('100%')
                .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
            }
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_LG,
              right: OrbitTokens.SPACE_LG,
              top: OrbitTokens.SPACE_LG,
              bottom: this.effectiveChildAgentId !== null
                ? OrbitTokens.SPACE_LG
                : (this.store.keyboardHeightVp > 0
                  ? OrbitTokens.SPACE_SM
                  : Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp))
            })
            .alignItems(HorizontalAlign.Center)
          }
          .align(Alignment.Top)
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        } else {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Blank()
            if (this.isSubagentTimelineLoading) {
              OrbitSpinner({ spinnerSize: 18, tone: 'muted' })
            } else {
              SymbolGlyph($r('sys.symbol.person_2'))
                .fontSize(28)
                .minFontScale(1)
                .maxFontScale(1)
                .fontWeight(FontWeight.Normal)
                .fontColor([ORBIT_COLOR.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .accessibilityLevel('no')
            }
            Text(
              this.resolvedStatus === 'running'
                ? $r('app.string.stage_working')
                : (this.isSubagentTimelineLoading
                  ? $r('app.string.common_loading')
                  : $r('app.string.subagent_empty_events'))
            )
              .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
              .textAlign(TextAlign.Center)
            Blank()
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          .alignItems(HorizontalAlign.Center)
        }
      } else {
        Column() {
          StageScopedRowsList({
            session: this.activeSessionForDisplay,
            scopeKey: this.currentTargetKey,
            hostId: this.effectiveHostId,
            agentId: this.effectiveAgentId,
            cwd: this.effectiveScopedCwd,
            isGenerating: this.resolvedStatus === 'running',
            bottomInsetVp: this.effectiveChildAgentId !== null
              ? OrbitTokens.SPACE_MD
              : (this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_SM
                : Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)),
            allowInterrupt: this.effectiveChildAgentId !== null,
            crewHostId: this.effectiveChildAgentId !== null ? this.effectiveHostId : this.directParentHostId,
            crewAgentId: this.effectiveChildAgentId !== null ? this.effectiveChildAgentId : this.directParentAgentId,
            inSheet: this.compactSheetMode,
            jumpButtonBottomOffsetVp: this.effectiveChildAgentId === null
              ? (this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_SM
                : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp + OrbitTokens.SPACE_XS))
              : 0
          })
        }
        .width('100%')
        .layoutWeight(1)
      }

      // Scoped pending Plan Review & Permission / Question Decision Dock for managed subagents
      if (this.boundSession !== null && this.effectiveChildAgentId !== null) {
        PlanReviewCard({
          scopedSession: this.boundSession,
          scopedHostId: this.tab.hostId.trim(),
          scopedAgentId: this.effectiveChildAgentId,
          scopedCwd: this.effectiveScopedCwd,
          maxCardHeightVp: this.scopedGateMaxCardHeightVp(true)
        })
        if (this.boundSession.pendingPlanApproval === null) {
          StickyDecisionDock({
            scopedSession: this.boundSession,
            scopedHostId: this.tab.hostId.trim(),
            scopedAgentId: this.effectiveChildAgentId,
            scopedCwd: this.effectiveScopedCwd,
            maxCardHeightVp: this.scopedGateMaxCardHeightVp(true)
          })
        }
      } else if (this.parentFallbackSession !== null) {
        // Desktop parity: active provider-native subagents surface their direct parent's pending gates.
        PlanReviewCard({
          scopedSession: this.parentFallbackSession,
          scopedHostId: this.directParentHostId,
          scopedAgentId: this.directParentAgentId,
          scopedCwd: this.effectiveScopedCwd,
          maxCardHeightVp: this.scopedGateMaxCardHeightVp(false)
        })
        if (this.parentFallbackSession.pendingPlanApproval === null) {
          StickyDecisionDock({
            scopedSession: this.parentFallbackSession,
            scopedHostId: this.directParentHostId,
            scopedAgentId: this.directParentAgentId,
            scopedCwd: this.effectiveScopedCwd,
            maxCardHeightVp: this.scopedGateMaxCardHeightVp(false)
          })
        }
      }

      if (this.effectiveChildAgentId !== null) {
        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(ORBIT_COLOR.hairline)
          .width('100%')

        Row({ space: OrbitTokens.SPACE_XS }) {
          TextInput({ placeholder: $r('app.string.subagent_steer_placeholder'), text: this.steerText })
            .attributeModifier(SCOPED_STEER_INPUT_MOD)
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .borderRadius(OrbitTokens.RADIUS_XL)
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .layoutWeight(1)
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string): void => {
              this.steerText = val;
            })
            .onSubmit((): void => {
              this.submitSteer();
            })

          Button($r('app.string.subagent_steer_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .enabled(this.steerText.trim().length > 0)
            .flexShrink(0)
            .onClick((): void => {
              this.submitSteer();
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .padding({
          left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_SM
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}

/**
 * Sibling Peer inspector tab (`kind === 'peer'`).
 * Strictly isolated by target identity (`scopeKey`, `tabId`, `hostId`, `agentId`) and directly
 * reuses `StageScopedRowsList` + `StageRowItemView` for 100% main-Stage parity (matching Desktop `AgentStagePane`).
 */
@ComponentV2
export struct OrbitScopedPeerTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private boundSession: OrbitStageSession | null = null;
  @Local private draftMsg: string = '';
  @Local private currentTargetKey: string = '';

  private loadSeq: number = 0;
  private lastTargetKey: string = '';
  private pinnedSessionKey: string = '';
  private isAlive: boolean = false;
  private activeRunningTickKey: string = '';
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  aboutToAppear(): void {
    this.isAlive = true;
    this.rebindPeer();
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.clearRunningTickRegistration();
    this.store.shellStore.setTextInputFocused(false);
    this.unpinPeerSession();
  }

  private clearRunningTickRegistration(): void {
    if (this.activeRunningTickKey.length > 0) {
      this.store.setScopedRunningTickActive(this.activeRunningTickKey, false);
      this.activeRunningTickKey = '';
    }
  }

  private syncRunningTickRegistration(): void {
    if (!this.isAlive) {
      this.clearRunningTickRegistration();
      return;
    }
    const nextKey = this.currentTargetKey.trim().length > 0
      ? `peer_tab:${this.currentTargetKey}`
      : '';
    const isRunning = this.isPeerRunning;
    if (this.activeRunningTickKey.length > 0 && this.activeRunningTickKey !== nextKey) {
      this.store.setScopedRunningTickActive(this.activeRunningTickKey, false);
      this.activeRunningTickKey = '';
    }
    if (nextKey.length === 0) {
      return;
    }
    this.store.setScopedRunningTickActive(nextKey, isRunning);
    this.activeRunningTickKey = isRunning ? nextKey : '';
  }

  @Monitor('isPeerRunning', 'currentTargetKey')
  onPeerRunningTickChanged(_mon: IMonitor): void {
    this.syncRunningTickRegistration();
  }

  private unpinPeerSession(): void {
    if (this.pinnedSessionKey.length > 0) {
      this.store.stageStore.unpinSession(this.pinnedSessionKey);
      this.pinnedSessionKey = '';
    }
  }

  @Monitor('tab', 'scopeKey')
  onTargetChanged(_mon: IMonitor): void {
    const nextKey = this.computeTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.rebindPeer();
    }
  }

  @Computed
  get boundSessionCommitKey(): string {
    if (this.boundSession === null) {
      return '';
    }
    return `${this.boundSession.key}:${this.boundSession.commitRevision}`;
  }

  @Monitor('fleetStore.hostDetailRevision', 'boundSessionCommitKey')
  onPeerStateChanged(_mon: IMonitor): void {
    if (this.boundSession !== null) {
      syncManagedSessionActiveTurn(this.boundSession, this.peerAgentCard);
    }
  }

  private computeTargetKey(): string {
    return encodeSidePanelKeyTuple(['peer', this.scopeKey, this.tab.tabId, this.tab.hostId, this.tab.agentId ?? '']);
  }

  private get peerAgentCard(): AgentCardDto | null {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return null;
    }
    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (host.length === 0 || agent.length === 0) {
      return null;
    }
    return this.store.findAgentCardOnHost(host, agent) ?? this.boundSession?.agent ?? null;
  }

  @Computed
  get peerHostLabel(): string {
    const _rev = this.fleetStore.fleetRevision;
    if (_rev < 0) {
      return this.tab.hostId.trim();
    }
    return resolveFriendlyHostLabel(this.store, this.tab.hostId);
  }

  @Computed
  get effectiveScopedCwd(): string {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return '';
    }
    const tabCwd = nonBlankPath(this.tab.cwd);
    if (tabCwd.length > 0) {
      return tabCwd;
    }
    if (this.boundSession !== null && this.boundSession.agent !== null) {
      const sessCwd = nonBlankPath(this.boundSession.agent.cwd);
      if (sessCwd.length > 0) {
        return sessCwd;
      }
    }
    const card = this.peerAgentCard;
    if (card !== null && nonBlankPath(card.cwd).length > 0) {
      return nonBlankPath(card.cwd);
    }
    return '';
  }

  private rebindPeer(): void {
    // Increment generation FIRST and clear stale draft & session before early return (P1-1).
    this.loadSeq += 1;
    this.unpinPeerSession();
    const nextTargetKey = this.computeTargetKey();
    this.lastTargetKey = nextTargetKey;
    this.currentTargetKey = nextTargetKey;
    if (this.draftMsg.length > 0) {
      this.store.shellStore.setTextInputFocused(false);
    }
    this.draftMsg = '';
    this.boundSession = null;

    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (host.length > 0 && agent.length > 0) {
      const bound = this.store.bindScopedManagedSession(host, agent);
      this.boundSession = bound;
      if (bound !== null) {
        this.pinnedSessionKey = bound.key;
        this.store.stageStore.pinSession(bound.key);
      }
      syncManagedSessionActiveTurn(this.boundSession, this.peerAgentCard);
    }
    this.syncRunningTickRegistration();
  }

  @Computed
  get hasPeerRows(): boolean {
    if (this.boundSession === null) {
      return false;
    }
    const _rev = this.boundSession.commitRevision;
    return _rev >= 0 && this.boundSession.stageRows.length > 0;
  }

  @Computed
  get isPeerRunning(): boolean {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return false;
    }
    const card = this.peerAgentCard;
    return card !== null && mapAgentCardToListStatus(card) === 'running';
  }

  @Computed
  get isPeerTimelineLoading(): boolean {
    return this.isPeerRunning || (this.boundSession !== null && this.boundSession.revision === 0);
  }

  private scopedGateMaxCardHeightVp(): number {
    return computeScopedGateMaxCardHeightVp(
      this.store.windowHeightVp,
      this.store.safeTopVp,
      this.store.safeBottomVp,
      this.store.keyboardHeightVp,
      this.compactSheetMode,
      true
    );
  }

  private sendToPeer(): void {
    const clean = this.draftMsg.trim();
    const targetHost = this.tab.hostId.trim();
    const targetAgent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (clean.length === 0 || targetHost.length === 0 || targetAgent.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.shellStore.setTextInputFocused(false);
    if (this.store.steerScopedAgent(targetHost, targetAgent, clean)) {
      this.draftMsg = '';
    }
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (!this.compactSheetMode) {
            Text(this.tab.title)
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text($r('app.string.peer_header_meta', this.peerHostLabel))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .ellipsisMode(EllipsisMode.CENTER)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.tab.agentId !== null && this.tab.agentId.length > 0) {
          Button($r('app.string.peer_focus_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .hoverEffect(HoverEffect.Highlight)
            .flexShrink(0)
            .onClick((): void => {
              if (this.tab.agentId !== null && this.tab.hostId.length > 0) {
                this.store.triggerHapticPreset('selection');
                this.store.openSessionFromDeepLink(this.tab.hostId, this.tab.agentId, '');
              }
            })
        }
      }
      .width('100%')
      .padding({
        left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        top: this.compactSheetMode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM,
        bottom: this.compactSheetMode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .width('100%')

      if (!this.hasPeerRows || this.boundSession === null) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          if (this.isPeerTimelineLoading) {
            OrbitSpinner({ spinnerSize: 18, tone: 'muted' })
          } else {
            SymbolGlyph($r('sys.symbol.person_2'))
              .fontSize(28)
              .minFontScale(1)
              .maxFontScale(1)
              .fontWeight(FontWeight.Normal)
              .fontColor([ORBIT_COLOR.fgMuted])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .accessibilityLevel('no')
          }
          Text(
            this.isPeerRunning
              ? $r('app.string.stage_working')
              : (this.isPeerTimelineLoading
                ? $r('app.string.common_loading')
                : $r('app.string.peer_empty_messages'))
          )
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            .textAlign(TextAlign.Center)
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        .alignItems(HorizontalAlign.Center)
      } else {
        Column() {
          StageScopedRowsList({
            session: this.boundSession,
            scopeKey: this.currentTargetKey,
            hostId: this.tab.hostId.trim(),
            agentId: this.tab.agentId !== null ? this.tab.agentId.trim() : '',
            cwd: this.effectiveScopedCwd,
            isGenerating: this.isPeerRunning,
            bottomInsetVp: OrbitTokens.SPACE_MD,
            inSheet: this.compactSheetMode
          })
        }
        .width('100%')
        .layoutWeight(1)
      }

      if (this.boundSession !== null && this.tab.agentId !== null && this.tab.agentId.trim().length > 0) {
        PlanReviewCard({
          scopedSession: this.boundSession,
          scopedHostId: this.tab.hostId.trim(),
          scopedAgentId: this.tab.agentId.trim(),
          scopedCwd: this.effectiveScopedCwd,
          maxCardHeightVp: this.scopedGateMaxCardHeightVp()
        })
        if (this.boundSession.pendingPlanApproval === null) {
          StickyDecisionDock({
            scopedSession: this.boundSession,
            scopedHostId: this.tab.hostId.trim(),
            scopedAgentId: this.tab.agentId.trim(),
            scopedCwd: this.effectiveScopedCwd,
            maxCardHeightVp: this.scopedGateMaxCardHeightVp()
          })
        }
      }

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .width('100%')

      Row({ space: OrbitTokens.SPACE_XS }) {
        TextInput({ placeholder: $r('app.string.peer_message_placeholder'), text: this.draftMsg })
          .attributeModifier(SCOPED_STEER_INPUT_MOD)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .borderRadius(OrbitTokens.RADIUS_XL)
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .layoutWeight(1)
          .onFocus((): void => {
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur((): void => {
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string): void => {
            this.draftMsg = val;
          })
          .onSubmit((): void => {
            this.sendToPeer();
          })

        Button($r('app.string.action_send'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_LG,
            right: OrbitTokens.SPACE_LG,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .enabled(this.draftMsg.trim().length > 0)
          .flexShrink(0)
          .onClick((): void => {
            this.sendToPeer();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({
        left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_XS,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_SM
          : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}

/**
 * Host-scoped Briefing tab (`kind === 'briefing'`).
 * Strictly consumes `tab.hostId` / `tab.agentId` via `getScopedBriefing` (P1-5),
 * separating panel tab semantics cleanly from the full-fleet `PersonalOverviewView`.
 */
@ComponentV2
export struct OrbitScopedBriefingTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private scopedBriefing: PersonalAgentBriefingDto | null = null;
  @Local private boundHostId: string = '';
  @Local private boundAgentId: string = '';
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  private loadSeq: number = 0;

  aboutToAppear(): void {
    this.refreshScopedBriefing();
  }

  @Computed
  get boundHostDetailRevision(): number {
    const _rev = this.fleetStore.hostDetailRevision;
    const host = this.tab.hostId.trim();
    if (_rev < 0 || host.length === 0) {
      return 0;
    }
    return this.fleetStore.getHostDetailRevision(host);
  }

  @Monitor('tab', 'scopeKey', 'fleetStore.fleetRevision', 'boundHostDetailRevision')
  onBriefingDependencyChanged(_mon: IMonitor): void {
    this.refreshScopedBriefing();
  }

  private refreshScopedBriefing(): void {
    this.loadSeq += 1;
    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    this.boundHostId = host;
    this.boundAgentId = agent;
    if (host.length === 0) {
      this.scopedBriefing = null;
      return;
    }
    this.scopedBriefing = this.store.getScopedBriefing(host, agent.length > 0 ? agent : null);
  }

  @Computed
  get scopedDecisions(): BriefingDecisionDto[] {
    if (this.scopedBriefing === null || this.boundHostId.length === 0) {
      return [];
    }
    const out: BriefingDecisionDto[] = [];
    const list = this.scopedBriefing.needs_you;
    for (let i = 0; i < list.length; i++) {
      if (
        list[i].host_id === this.boundHostId &&
        (this.boundAgentId.length === 0 || list[i].agent_id === this.boundAgentId)
      ) {
        out.push(list[i]);
      }
    }
    return out;
  }

  @Computed
  get scopedWorkers(): BriefingWorkerDto[] {
    if (this.scopedBriefing === null || this.boundHostId.length === 0) {
      return [];
    }
    const seen: Set<string> = new Set<string>();
    const out: BriefingWorkerDto[] = [];
    const addWorker = (w: BriefingWorkerDto): void => {
      if (w.host_id !== this.boundHostId) {
        return;
      }
      if (this.boundAgentId.length > 0 && w.agent_id !== this.boundAgentId) {
        return;
      }
      const key = `${w.host_id}::${w.agent_id}`;
      if (seen.has(key)) {
        return;
      }
      seen.add(key);
      out.push(w);
    };
    const missions = this.scopedBriefing.missions ?? [];
    for (let i = 0; i < missions.length; i++) {
      addWorker(missions[i].root);
      const workers = missions[i].workers ?? [];
      for (let j = 0; j < workers.length; j++) {
        addWorker(workers[j]);
      }
    }
    const others = this.scopedBriefing.other_active ?? [];
    for (let i = 0; i < others.length; i++) {
      addWorker(others[i]);
    }
    return out;
  }

  @Computed
  get briefingListItems(): ScopedBriefingListItem[] {
    const out: ScopedBriefingListItem[] = [];
    const decisions = this.scopedDecisions;
    for (let i = 0; i < decisions.length; i += 1) {
      const dec = decisions[i];
      out.push({
        key: `sb_dec_${this.boundHostId}_${dec.key}`,
        kind: 'decision',
        decision: dec,
        worker: null,
        workersCount: 0,
        isFirstSection: false
      });
    }
    const workers = this.scopedWorkers;
    if (workers.length > 0) {
      out.push({
        key: `sb_hdr_workers_${this.boundHostId}`,
        kind: 'workers_header',
        decision: null,
        worker: null,
        workersCount: workers.length,
        isFirstSection: decisions.length === 0
      });
      for (let i = 0; i < workers.length; i += 1) {
        const w = workers[i];
        out.push({
          key: `sb_wrk_${w.host_id}_${w.agent_id}`,
          kind: 'worker',
          decision: null,
          worker: w,
          workersCount: 0,
          isFirstSection: false
        });
      }
    }
    return out;
  }

  @Computed
  get hostHeaderLabel(): string {
    if (this.scopedBriefing !== null && this.scopedBriefing.hosts.length > 0) {
      const name = this.scopedBriefing.hosts[0].name.trim();
      if (name.length > 0) {
        return name;
      }
    }
    return resolveFriendlyHostLabel(this.store, this.boundHostId);
  }

  private renderWorkerDotColor(state: string): ResourceColor {
    if (state === 'running') {
      return ORBIT_COLOR.accentPrimary;
    }
    if (state === 'awaiting') {
      return ORBIT_COLOR.statusWarning;
    }
    if (state === 'error') {
      return ORBIT_COLOR.statusDanger;
    }
    return ORBIT_COLOR.statusDirect;
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (!this.compactSheetMode) {
            Text($r('app.string.briefing_tab_header', this.hostHeaderLabel))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .ellipsisMode(EllipsisMode.CENTER)
          } else {
            Text(this.hostHeaderLabel)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .ellipsisMode(EllipsisMode.CENTER)
          }
          Text(
            $r(
              'app.string.briefing_tab_counts',
              this.scopedDecisions.length,
              this.scopedBriefing?.counts.running ?? 0,
              this.scopedBriefing?.counts.done_recent ?? 0
            )
          )
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.arrow_clockwise'),
          iconSize: 16,
          iconColor: ORBIT_COLOR.iconPrimary,
          accessibilityLabel: $r('app.string.action_refresh'),
          buttonSize: OrbitTokens.HIT_COMPACT,
          useImmersiveMaterial: false,
          showFallbackBorder: false,
          onAction: (): void => {
            this.refreshScopedBriefing();
            const host = this.tab.hostId.trim();
            if (host.length > 0) {
              this.fleetStore.reloadHostAsync(host).catch((_err: Object): void => {});
            }
          }
        })
          .flexShrink(0)
      }
      .width('100%')
      .padding({
        left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        top: this.compactSheetMode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM,
        bottom: this.compactSheetMode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .width('100%')

      if (this.briefingListItems.length === 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          SymbolGlyph($r('sys.symbol.checkmark_circle'))
            .fontSize(28)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.statusDirect])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
          Text($r('app.string.briefing_tab_all_clear'))
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            .textAlign(TextAlign.Center)
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          Repeat<ScopedBriefingListItem>(this.briefingListItems)
            .key((row: ScopedBriefingListItem): string => row.key)
            .templateId((row: ScopedBriefingListItem): string => row.kind)
            .template('decision', (ri: RepeatItem<ScopedBriefingListItem>) => {
              ListItem() {
                if (ri.item.decision !== null) {
                  Column({ space: OrbitTokens.SPACE_XS }) {
                    Text(
                      ri.item.decision.agent_title.length > 0
                        ? ri.item.decision.agent_title
                        : ri.item.decision.kind
                    )
                      .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${ri.item.decision.host_name} · ${ri.item.decision.summary}`)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(
                    orbitInteractiveRowBg(ORBIT_COLOR.listCard, ORBIT_COLOR.headerBtnPressed, true)
                  )
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .shadow(ShadowStyle.OUTER_DEFAULT_XS)
                  .hoverEffect(HoverEffect.Highlight)
                  .alignItems(HorizontalAlign.Start)
                  .onClick((): void => {
                    const dec = ri.item.decision;
                    if (
                      dec !== null &&
                      dec.host_id === this.boundHostId &&
                      (this.boundAgentId.length === 0 || dec.agent_id === this.boundAgentId)
                    ) {
                      this.store.triggerHapticPreset('selection');
                      this.store.openSessionFromDeepLink(dec.host_id, dec.agent_id, 'permission_required');
                    }
                  })
                }
              }
            })
            .template('workers_header', (ri: RepeatItem<ScopedBriefingListItem>) => {
              ListItem() {
                OrbitSectionHeader({
                  title: $r('app.string.briefing_tab_workers_section', ri.item.workersCount),
                  isFirst: ri.item.isFirstSection
                })
              }
            })
            .template('worker', (ri: RepeatItem<ScopedBriefingListItem>) => {
              ListItem() {
                if (ri.item.worker !== null) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row()
                      .width(OrbitTokens.DOT_SIZE_LG)
                      .height(OrbitTokens.DOT_SIZE_LG)
                      .borderRadius(4)
                      .backgroundColor(this.renderWorkerDotColor(ri.item.worker.state))
                      .flexShrink(0)
                    Column({ space: OrbitTokens.SPACE_MICRO }) {
                      Text(
                        ri.item.worker.title.trim().length > 0
                          ? ri.item.worker.title.trim()
                          : ri.item.worker.agent_id
                      )
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      if (
                        ri.item.worker.step_preview.trim().length > 0 ||
                        ri.item.worker.host_name.trim().length > 0
                      ) {
                        Text(
                          ri.item.worker.step_preview.trim().length > 0
                            ? `${ri.item.worker.host_name} · ${ri.item.worker.step_preview.trim()}`
                            : ri.item.worker.host_name
                        )
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(
                    orbitInteractiveRowBg(ORBIT_COLOR.listCard, ORBIT_COLOR.headerBtnPressed, true)
                  )
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .shadow(ShadowStyle.OUTER_DEFAULT_XS)
                  .hoverEffect(HoverEffect.Highlight)
                  .alignItems(VerticalAlign.Center)
                  .onClick((): void => {
                    const w = ri.item.worker;
                    if (w !== null) {
                      this.store.triggerHapticPreset('selection');
                      this.store.openSessionFromDeepLink(w.host_id, w.agent_id, '');
                    }
                  })
                }
              }
            })
            .each((_ri: RepeatItem<ScopedBriefingListItem>) => {
              ListItem() {}
            })
            .virtualScroll({ totalCount: this.briefingListItems.length })
        }
        .width('100%')
        .layoutWeight(1)
        .cachedCount(6)
        .padding({
          left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_SM
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
