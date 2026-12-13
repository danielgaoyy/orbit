import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import {
  AgentCardDto,
  BriefingDecisionDto,
  BriefingWorkerDto,
  PersonalAgentBriefingDto,
  ProviderSubagentDescriptorDto,
  SessionSubagentEntryDto,
  StageTurnDto,
  formatProviderLabel,
  nonBlankPath,
  resolveSubagentActualHostId,
  resolveSubagentDirectParentAgentId,
  resolveSubagentDirectParentHostId
} from '../../model/OrbitTypes';
import {
  isAgentCardArchived,
  mapAgentCardToListStatus,
  mapManagedSubagentCardStatus,
  mapProviderSubagentStatus,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveAgentListStatusResource,
  resolveCompactAgentModelLabel,
  resolveCrewSubagentRowStatus
} from '../../model/OrbitAgentDisplayModel';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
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
import { OrbitSubagentAvatar } from '../common/OrbitSubagentAvatar';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import { PlanReviewCard } from '../stage/PlanReviewCard';
import {
  ActiveTurnAgentStatusInput,
  hasStreamingAssistantMessage,
  resolveActiveTurnKeyFromState
} from '../stage/StageFoldLogic';
import { StageDelegatedDirectiveCard } from '../stage/StageAgentMessageCard';
import { StageScopedRowsList } from '../stage/StageScopedRowsList';
import { StickyDecisionDock } from '../stage/StickyDecisionDock';

import {
  MANAGED_STALE_TAIL_HOLD_MS,
  MANAGED_SUBAGENT_HYDRATION_TIMEOUT_MS,
  OrbitSubagentTabAvatar,
  OrbitSubagentTabAvatarState,
  PROVIDER_SUBAGENT_HYDRATION_TIMEOUT_MS,
  SCOPED_STEER_INPUT_MOD,
  SUBAGENT_SPINNER_DELAY_MS,
  computeScopedGateMaxCardHeightVp,
  findMatchingSubagentEntry,
  findProviderSubagentDescriptor,
  hasProviderTurnContent,
  isProjectedProviderPromptOnly,
  lookupSubagentEntryInScope,
  resolveFriendlyHostLabel,
  resolveSubagentRevealTransition,
  resolveSubagentTabAvatarState,
  resolveTabChildAgentId,
  resolveTabDirectParentAgentId,
  resolveTabDirectParentHostId,
  resolveTabProviderSubagentId,
  syncManagedSessionActiveTurn
} from './OrbitScopedAgentTabHelpers';

@ComponentV2
export struct OrbitScopedSubagentTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private boundSession: OrbitStageSession | null = null;
  @Local private providerSession: OrbitStageSession = new OrbitStageSession('', '');
  @Local private providerEmptyPrompt: string = '';
  @Local private awaitingProviderCatchup: boolean = false;
  @Local private awaitingManagedCatchup: boolean = false;
  @Local private holdingStaleManagedTail: boolean = false;
  @Local private showHydrationSpinner: boolean = false;
  @Local private shouldAnimateContentReveal: boolean = false;
  @Local private currentTargetKey: string = '';

  private loadSeq: number = 0;
  private lastTargetKey: string = '';
  private pinnedSessionKey: string = '';
  private lastProviderTurnsJson: string = '';
  private lastProviderDescriptorFp: string = '';
  private lastProviderSubRev: number = -1;
  private lastProviderHostRev: number = -1;
  private lastManagedCardSeqFetched: number = 0;
  private providerHydrationTimerId: number = -1;
  private managedHydrationTimerId: number = -1;
  private staleManagedHoldTimerId: number = -1;
  private spinnerRevealTimerId: number = -1;
  private didHoldStaleManagedThisBind: boolean = false;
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
    this.clearAllHydrationWaits();
    this.clearRunningTickRegistration();
    this.unpinBoundSession();
  }

  private clearSpinnerRevealTimer(): void {
    if (this.spinnerRevealTimerId !== -1) {
      clearTimeout(this.spinnerRevealTimerId);
      this.spinnerRevealTimerId = -1;
    }
    if (this.showHydrationSpinner) {
      this.showHydrationSpinner = false;
    }
  }

  private armSpinnerReveal(expectedSeq: number): void {
    if (this.showHydrationSpinner || this.spinnerRevealTimerId !== -1) {
      return;
    }
    this.spinnerRevealTimerId = setTimeout((): void => {
      this.spinnerRevealTimerId = -1;
      if (!this.isAlive || this.loadSeq !== expectedSeq) {
        return;
      }
      if (this.awaitingProviderCatchup || this.awaitingManagedCatchup || this.holdingStaleManagedTail) {
        this.showHydrationSpinner = true;
      }
    }, SUBAGENT_SPINNER_DELAY_MS);
  }

  private syncSpinnerAfterWaitCleared(): void {
    if (!this.awaitingProviderCatchup && !this.awaitingManagedCatchup && !this.holdingStaleManagedTail) {
      this.clearSpinnerRevealTimer();
    }
  }

  private clearProviderHydrationWait(): void {
    if (this.providerHydrationTimerId !== -1) {
      clearTimeout(this.providerHydrationTimerId);
      this.providerHydrationTimerId = -1;
    }
    if (this.awaitingProviderCatchup) {
      this.awaitingProviderCatchup = false;
    }
    this.syncSpinnerAfterWaitCleared();
  }

  private clearManagedHydrationWait(): void {
    if (this.managedHydrationTimerId !== -1) {
      clearTimeout(this.managedHydrationTimerId);
      this.managedHydrationTimerId = -1;
    }
    if (this.awaitingManagedCatchup) {
      this.awaitingManagedCatchup = false;
    }
    this.syncSpinnerAfterWaitCleared();
  }

  private clearStaleManagedHold(): void {
    if (this.staleManagedHoldTimerId !== -1) {
      clearTimeout(this.staleManagedHoldTimerId);
      this.staleManagedHoldTimerId = -1;
    }
    if (this.holdingStaleManagedTail) {
      this.holdingStaleManagedTail = false;
    }
    this.syncSpinnerAfterWaitCleared();
  }

  private clearAllHydrationWaits(): void {
    this.clearProviderHydrationWait();
    this.clearManagedHydrationWait();
    this.clearStaleManagedHold();
    this.clearSpinnerRevealTimer();
  }

  private beginProviderHydrationWait(expectedSeq: number): void {
    if (!this.store.isHostOnlineForHydration(this.directParentHostId)) {
      this.clearProviderHydrationWait();
      return;
    }
    if (this.providerHydrationTimerId !== -1) {
      clearTimeout(this.providerHydrationTimerId);
      this.providerHydrationTimerId = -1;
    }
    this.awaitingProviderCatchup = true;
    this.shouldAnimateContentReveal = true;
    this.armSpinnerReveal(expectedSeq);
    this.providerHydrationTimerId = setTimeout((): void => {
      this.providerHydrationTimerId = -1;
      if (!this.isAlive || this.loadSeq !== expectedSeq) {
        return;
      }
      this.reloadProviderTurns(false);
      this.awaitingProviderCatchup = false;
      this.syncSpinnerAfterWaitCleared();
    }, PROVIDER_SUBAGENT_HYDRATION_TIMEOUT_MS);
  }

  private beginManagedHydrationWait(expectedSeq: number): void {
    if (this.managedHydrationTimerId !== -1) {
      clearTimeout(this.managedHydrationTimerId);
      this.managedHydrationTimerId = -1;
    }
    this.awaitingManagedCatchup = true;
    this.shouldAnimateContentReveal = true;
    this.armSpinnerReveal(expectedSeq);
    this.managedHydrationTimerId = setTimeout((): void => {
      this.managedHydrationTimerId = -1;
      if (!this.isAlive || this.loadSeq !== expectedSeq) {
        return;
      }
      this.awaitingManagedCatchup = false;
      this.syncSpinnerAfterWaitCleared();
    }, MANAGED_SUBAGENT_HYDRATION_TIMEOUT_MS);
  }

  private beginStaleManagedHold(expectedSeq: number): void {
    if (this.didHoldStaleManagedThisBind) {
      return;
    }
    this.didHoldStaleManagedThisBind = true;
    if (this.staleManagedHoldTimerId !== -1) {
      clearTimeout(this.staleManagedHoldTimerId);
      this.staleManagedHoldTimerId = -1;
    }
    this.holdingStaleManagedTail = true;
    this.shouldAnimateContentReveal = true;
    this.armSpinnerReveal(expectedSeq);
    this.staleManagedHoldTimerId = setTimeout((): void => {
      this.staleManagedHoldTimerId = -1;
      if (!this.isAlive || this.loadSeq !== expectedSeq) {
        return;
      }
      this.holdingStaleManagedTail = false;
      this.syncSpinnerAfterWaitCleared();
    }, MANAGED_STALE_TAIL_HOLD_MS);
  }

  private reconcileManagedHydrationState(card: AgentCardDto | null): void {
    const sess = this.boundSession;
    if (sess === null) {
      this.clearManagedHydrationWait();
      this.clearStaleManagedHold();
      return;
    }
    const targetHost = this.tab.hostId.trim();
    const isOnline = this.store.isHostOnlineForHydration(targetHost);
    const hasStaleTail = isOnline && card !== null && card.latest_seq > sess.latestSeq;
    if (sess.stageRows.length > 0) {
      if (this.awaitingManagedCatchup) {
        if (hasStaleTail) {
          // Arm stale-tail hold BEFORE clearing awaitingManagedCatchup so an already-visible
          // spinner never blinks off and back on between replica load and remote catchup.
          this.beginStaleManagedHold(this.loadSeq);
        }
        this.clearManagedHydrationWait();
        if (this.holdingStaleManagedTail) {
          return;
        }
      }
      if (this.holdingStaleManagedTail && !hasStaleTail) {
        this.clearStaleManagedHold();
      }
      return;
    }
    // Note: when a cold managed subagent has no local timeline yet, Rust's `ensure_stage_fresh_and_read`
    // builds an empty `revision = 1` snapshot whose `latest_seq` falls back to `card.latest_seq`, so
    // `card.latest_seq > sess.latestSeq` is false even though zero turns have landed yet. Keep waiting
    // (bounded by `MANAGED_SUBAGENT_HYDRATION_TIMEOUT_MS`) whenever the host is online and `card.latest_seq > 0`.
    const expectsRemoteRows = isOnline && card !== null && card.latest_seq > 0;
    if (this.awaitingManagedCatchup && sess.revision > 0 && !hasStaleTail && !expectsRemoteRows) {
      this.clearManagedHydrationWait();
    }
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
      this.reloadProviderTurns(true, true);
    }
  }

  @Monitor('store.providerSubagentRevision', 'fleetStore.hostDetailRevision')
  onSubagentStateChanged(_mon: IMonitor): void {
    if (this.boundSession !== null) {
      const childCard = this.childAgentCard;
      syncManagedSessionActiveTurn(this.boundSession, childCard);
      this.reconcileManagedHydrationState(childCard);
      if (
        childCard !== null &&
        childCard.latest_seq > this.boundSession.latestSeq &&
        childCard.latest_seq > this.lastManagedCardSeqFetched
      ) {
        this.lastManagedCardSeqFetched = childCard.latest_seq;
        this.store.stageStore
          .fetchIncremental(this.boundSession, this.store.stageTailLimit())
          .catch((_err: Object) => {});
      }
      return;
    }
    if (this.effectiveChildAgentId === null && this.effectiveProviderSubagentId !== null) {
      const descFp = this.providerDescriptorFingerprint;
      const subRev = this.store.providerSubagentRevision;
      const hostRev = this.fleetStore.hostDetailRevision;
      if (
        descFp === this.lastProviderDescriptorFp &&
        subRev === this.lastProviderSubRev &&
        hostRev === this.lastProviderHostRev
      ) {
        return;
      }
      this.lastProviderDescriptorFp = descFp;
      this.lastProviderSubRev = subRev;
      this.lastProviderHostRev = hostRev;
      this.reloadProviderTurns(false);
    }
  }

  @Computed
  get boundSessionCommitKey(): string {
    if (this.boundSession === null) {
      return '';
    }
    return `${this.boundSession.key}:${this.boundSession.revision}:${this.boundSession.commitRevision}`;
  }

  @Monitor('boundSessionCommitKey')
  onBoundSessionCommitted(_mon: IMonitor): void {
    if (this.boundSession !== null) {
      const childCard = this.childAgentCard;
      syncManagedSessionActiveTurn(this.boundSession, childCard);
      this.reconcileManagedHydrationState(childCard);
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
    if (provId === null) {
      return null;
    }
    return findProviderSubagentDescriptor(
      this.store,
      this.directParentHostId,
      this.directParentAgentId,
      provId
    );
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
      const base = mapAgentCardToListStatus(child);
      if (isAgentCardArchived(child) && (base === 'running' || base === 'awaiting_permission')) {
        return 'completed';
      }
      return base;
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
    return !this.store.isSessionFocusedOnMainStage(this.tab.hostId.trim(), child.agent_id);
  }

  @Computed
  get hasContextMetaRow(): boolean {
    return (
      this.effectiveProvider.length > 0 ||
      this.runtimeMetaSummary.length > 0 ||
      this.worktreeBranch.length > 0 ||
      this.remoteHostBadge.length > 0
    );
  }

  @Computed
  get showFocusInMainStageAction(): boolean {
    return this.canFocusInMainStage && this.effectiveChildAgentId !== null;
  }

  @Computed
  get shouldShowContextHeader(): boolean {
    return !this.compactSheetMode || this.hasContextMetaRow || this.showFocusInMainStageAction;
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
  get isAwaitingInitialCatchup(): boolean {
    return this.awaitingProviderCatchup || this.awaitingManagedCatchup || this.holdingStaleManagedTail;
  }

  @Computed
  get isSubagentTimelineLoading(): boolean {
    if (this.resolvedStatus === 'running') {
      return true;
    }
    if (this.boundSession !== null) {
      return this.awaitingManagedCatchup || this.holdingStaleManagedTail || this.boundSession.revision === 0;
    }
    if (this.effectiveProviderSubagentId !== null) {
      return this.awaitingProviderCatchup;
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
    this.clearAllHydrationWaits();
    this.unpinBoundSession();
    const nextTargetKey = this.computeTargetKey();
    this.lastTargetKey = nextTargetKey;
    this.currentTargetKey = nextTargetKey;
    this.boundSession = null;
    this.providerEmptyPrompt = '';
    this.shouldAnimateContentReveal = false;
    this.didHoldStaleManagedThisBind = false;
    this.lastProviderTurnsJson = '';
    this.lastProviderDescriptorFp = this.providerDescriptorFingerprint;
    this.lastProviderSubRev = this.store.providerSubagentRevision;
    this.lastProviderHostRev = this.fleetStore.hostDetailRevision;
    this.lastManagedCardSeqFetched = 0;
    this.didRetryEmptyProviderSub = false;
    this.providerSession = new OrbitStageSession(
      this.effectiveHostId,
      this.effectiveProviderSubagentId ?? ''
    );

    const childId = this.effectiveChildAgentId;
    if (childId !== null && this.tab.hostId.trim().length > 0) {
      const targetHost = this.tab.hostId.trim();
      const bound = this.store.bindScopedManagedSession(targetHost, childId);
      this.boundSession = bound;
      if (bound !== null) {
        this.pinnedSessionKey = bound.key;
        this.store.stageStore.pinSession(bound.key);
      }
      const card = this.childAgentCard;
      syncManagedSessionActiveTurn(this.boundSession, card);
      if (bound !== null && this.store.isHostOnlineForHydration(targetHost)) {
        if (bound.stageRows.length === 0) {
          if (bound.revision === 0 || (card !== null && card.latest_seq > 0)) {
            this.beginManagedHydrationWait(this.loadSeq);
          }
        } else if (card !== null && card.latest_seq > bound.latestSeq) {
          this.beginStaleManagedHold(this.loadSeq);
        }
      }
    } else if (this.effectiveProviderSubagentId !== null) {
      this.reloadProviderTurns(true);
    }
    this.syncRunningTickRegistration();
  }

  private reloadProviderTurns(subscribe: boolean, forceSubscribe: boolean = false): void {
    const provId = this.effectiveProviderSubagentId;
    if (provId === null || this.directParentHostId.length === 0 || this.directParentAgentId.length === 0) {
      this.clearProviderHydrationWait();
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
      subscribe,
      forceSubscribe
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
          true,
          true
        );
      }
      return;
    }
    if (turns.length > 0) {
      this.didRetryEmptyProviderSub = false;
    }
    this.lastProviderTurnsJson = fingerprint;
    if (turns.length === 0) {
      this.providerEmptyPrompt = '';
      this.providerSession.applyTurnsSnapshot([], isRunning, false);
      if (subscribe) {
        this.beginProviderHydrationWait(this.loadSeq);
      }
      return;
    }
    if (isProjectedProviderPromptOnly(turns, provId)) {
      const syntheticText = (turns[0].user_prompt?.text ?? '').trim();
      this.providerEmptyPrompt = syntheticText;
      this.providerSession.applyTurnsSnapshot([], false, false);
      if (subscribe) {
        this.beginProviderHydrationWait(this.loadSeq);
      }
      return;
    }
    this.clearProviderHydrationWait();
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

  @Computed
  get hasVisibleScopedGateDock(): boolean {
    const gateSession = (this.boundSession !== null && this.effectiveChildAgentId !== null)
      ? this.boundSession
      : this.parentFallbackSession;
    if (gateSession === null) {
      return false;
    }
    const _aux = gateSession.auxRevision;
    return _aux >= 0 && (
      gateSession.pendingPlanApproval !== null ||
      gateSession.pendingPermissions.length > 0 ||
      gateSession.pendingQuestions.length > 0
    );
  }

  private resolvedBottomSafeInsetVp(baseVp: number): number {
    if (this.store.keyboardHeightVp > 0) {
      return OrbitTokens.SPACE_SM;
    }
    return Math.max(baseVp, this.store.safeBottomVp);
  }

  build() {
    Column({ space: 0 }) {
      // Semantic context header (status is expressed by the leading OrbitSubagentAvatar in the title header)
      if (this.shouldShowContextHeader) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          if (!this.compactSheetMode) {
            OrbitSubagentTabAvatar({
              tab: this.tab,
              boundSession: this.boundSession,
              avatarSize: 28,
              showStatusBadge: true,
              cutoutColor: ORBIT_COLOR.canvas
            })
          }

          Column({ space: OrbitTokens.SPACE_MICRO }) {
            if (!this.compactSheetMode) {
              Text(this.tab.title)
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            if (this.hasContextMetaRow) {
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
                      icon: OrbitGlyph.GIT_BRANCH,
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
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          .clip(true)

          if (this.showFocusInMainStageAction) {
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
        }
        .width('100%')
        .constraintSize({ minHeight: this.compactSheetMode ? OrbitTokens.CONTROL_PILL_MD : 0 })
        .padding({
          left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          top: this.compactSheetMode && this.showFocusInMainStageAction
            ? OrbitTokens.SPACE_XS
            : OrbitTokens.SPACE_SM,
          bottom: this.compactSheetMode && this.showFocusInMainStageAction
            ? OrbitTokens.SPACE_XS
            : OrbitTokens.SPACE_SM
        })
        .alignItems(VerticalAlign.Center)

        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(ORBIT_COLOR.hairline)
          .width('100%')
      }

      // Unified Main-Stage Conversation Stream (identical StageRowItemView across main & subagents)
      if (!this.hasDisplayRows || this.holdingStaleManagedTail) {
        if (this.isAwaitingInitialCatchup) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            if (this.showHydrationSpinner) {
              Blank()
              OrbitSpinner({ spinnerSize: 18, tone: 'muted' })
              Text(
                this.resolvedStatus === 'running'
                  ? $r('app.string.stage_working')
                  : $r('app.string.common_loading')
              )
                .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
                .textAlign(TextAlign.Center)
              Blank()
            }
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          .alignItems(HorizontalAlign.Center)
        } else if (this.providerEmptyPrompt.length > 0) {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_MD }) {
              StageDelegatedDirectiveCard({
                bodyText: this.providerEmptyPrompt,
                sourceAgentId: this.directParentAgentId,
                sourceHostId: this.directParentHostId,
                hostId: this.effectiveHostId,
                agentId: this.effectiveAgentId,
                cwd: this.effectiveScopedCwd
              })
                .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
              if (this.resolvedStatus === 'running') {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  OrbitSpinner({ spinnerSize: 14, tone: 'muted' })
                  Text($r('app.string.stage_working'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                    .maxLines(1)
                }
                .width('100%')
                .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
                .alignItems(VerticalAlign.Center)
              }
            }
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_LG,
              right: OrbitTokens.SPACE_LG,
              top: OrbitTokens.SPACE_LG,
              bottom: this.resolvedBottomSafeInsetVp(OrbitTokens.SPACE_LG)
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
            bottomInsetVp: this.hasVisibleScopedGateDock
              ? OrbitTokens.SPACE_MD
              : this.resolvedBottomSafeInsetVp(OrbitTokens.SPACE_LG),
            crewHostId: this.effectiveChildAgentId !== null ? this.effectiveHostId : this.directParentHostId,
            crewAgentId: this.effectiveChildAgentId !== null ? this.effectiveChildAgentId : this.directParentAgentId,
            inSheet: this.compactSheetMode,
            isProviderSubagent: this.effectiveChildAgentId === null && this.effectiveProviderSubagentId !== null,
            delegatedParentHostId: this.directParentHostId,
            delegatedParentAgentId: this.directParentAgentId,
            jumpButtonBottomOffsetVp: this.hasVisibleScopedGateDock
              ? 0
              : (this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_SM
                : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp + OrbitTokens.SPACE_XS))
          })
        }
        .width('100%')
        .layoutWeight(1)
        .transition(
          resolveSubagentRevealTransition(
            this.shouldAnimateContentReveal && !this.store.shellStore.reducedMotion
          )
        )
      }

      // Scoped pending Plan Review & Permission / Question Decision Dock (Desktop SubagentTab parity:
      // no bottom steer input/button; keep safe-area inset below any active gate card).
      if (this.boundSession !== null && this.effectiveChildAgentId !== null) {
        Column({ space: 0 }) {
          PlanReviewCard({
            scopedSession: this.boundSession,
            scopedHostId: this.tab.hostId.trim(),
            scopedAgentId: this.effectiveChildAgentId,
            scopedCwd: this.effectiveScopedCwd,
            maxCardHeightVp: this.scopedGateMaxCardHeightVp(false)
          })
          if (this.boundSession.pendingPlanApproval === null) {
            StickyDecisionDock({
              scopedSession: this.boundSession,
              scopedHostId: this.tab.hostId.trim(),
              scopedAgentId: this.effectiveChildAgentId,
              scopedCwd: this.effectiveScopedCwd,
              maxCardHeightVp: this.scopedGateMaxCardHeightVp(false)
            })
          }
        }
        .width('100%')
        .padding({
          bottom: this.hasVisibleScopedGateDock
            ? this.resolvedBottomSafeInsetVp(OrbitTokens.SPACE_SM)
            : 0
        })
      } else if (this.parentFallbackSession !== null) {
        // Desktop parity: active provider-native subagents surface their direct parent's pending gates.
        Column({ space: 0 }) {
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
        .width('100%')
        .padding({
          bottom: this.hasVisibleScopedGateDock
            ? this.resolvedBottomSafeInsetVp(OrbitTokens.SPACE_SM)
            : 0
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
