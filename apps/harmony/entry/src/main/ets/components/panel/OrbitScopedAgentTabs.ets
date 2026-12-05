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
import { OrbitPersonalAgentStore } from '../../model/stores/OrbitPersonalAgentStore';
import {
  OrbitSidePanelTab,
  encodeSidePanelKeyTuple
} from '../../model/stores/OrbitSidePanelStore';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitInputSubhead,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitIcon, OrbitSpinner, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import { PlanReviewCard } from '../stage/PlanReviewCard';
import {
  ActiveTurnAgentStatusInput,
  hasStreamingAssistantMessage,
  resolveActiveTurnKeyFromState
} from '../stage/StageFoldLogic';
import { StageScopedRowsList } from '../stage/StageRowViews';
import { StickyDecisionDock } from '../stage/StickyDecisionDock';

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
  private lastProviderHostDetailRev: number = -1;
  private lastProviderSubRev: number = -1;
  private didRetryEmptyProviderSub: boolean = false;
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  aboutToAppear(): void {
    this.rebindToCurrentTarget();
  }

  aboutToDisappear(): void {
    this.unpinBoundSession();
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
      const parentRev = this.fleetStore.getHostDetailRevision(this.directParentHostId);
      const subRev = this.store.providerSubagentRevision;
      if (parentRev === this.lastProviderHostDetailRev && subRev === this.lastProviderSubRev) {
        return;
      }
      this.lastProviderHostDetailRev = parentRev;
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

  private get providerDescriptor(): ProviderSubagentDescriptorDto | null {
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

  private get effectiveScopedCwd(): string {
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
    this.steerText = '';
    this.boundSession = null;
    this.providerEmptyPrompt = '';
    this.lastProviderTurnsJson = '';
    this.lastProviderHostDetailRev = this.fleetStore.getHostDetailRevision(this.directParentHostId);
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
      return;
    }
    if (this.effectiveProviderSubagentId !== null) {
      this.reloadProviderTurns(true);
    }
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

  private get parentFallbackSession(): OrbitStageSession | null {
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
    return this.store.stageStore.getSession(this.directParentHostId, this.directParentAgentId);
  }

  private manualRefresh(): void {
    if (this.boundSession !== null) {
      this.store.stageStore.fetchIncremental(this.boundSession, 24).catch((_err: Object) => {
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
    if (this.store.steerScopedAgent(targetHost, childId, clean)) {
      this.steerText = '';
    }
  }

  private statusDotColor(status: string): ResourceColor {
    if (status === 'awaiting_permission') {
      return this.store.palette.statusWarning;
    }
    if (status === 'failed') {
      return this.store.palette.statusDanger;
    }
    if (status === 'running') {
      return this.store.palette.statusDirect;
    }
    return this.store.palette.fgMuted;
  }

  private statusTextColor(status: string): ResourceColor {
    if (status === 'awaiting_permission') {
      return this.store.palette.statusWarning;
    }
    if (status === 'failed') {
      return this.store.palette.statusDanger;
    }
    if (status === 'running') {
      return this.store.palette.fgSecondary;
    }
    return this.store.palette.fgMuted;
  }

  build() {
    Column({ space: 0 }) {
      // Desktop-parity semantic context header (`subagent-context-header`)
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          if (!this.compactSheetMode) {
            Text(this.tab.title)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Row({ space: 6 }) {
            if (this.effectiveProvider.length > 0) {
              OrbitProviderBrandIcon({
                provider: this.effectiveProvider,
                iconSize: 12
              })
            }
            if (this.runtimeMetaSummary.length > 0) {
              Text(this.runtimeMetaSummary)
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            if (this.worktreeBranch.length > 0) {
              Row({ space: 3 }) {
                OrbitIcon({
                  icon: $r('app.media.ic_lucide_git_branch'),
                  iconSize: 10,
                  iconColor: this.store.palette.fgMuted
                })
                Text(this.worktreeBranch)
                  .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .constraintSize({ maxWidth: 96 })
              }
              .padding({ left: 5, right: 5, top: 2, bottom: 2 })
              .borderRadius(OrbitTokens.RADIUS_XS)
              .backgroundColor(this.store.palette.recessed)
              .alignItems(VerticalAlign.Center)
            }
            if (this.remoteHostBadge.length > 0) {
              Text(this.remoteHostBadge)
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 96 })
                .padding({ left: 5, right: 5, top: 2, bottom: 2 })
                .borderRadius(OrbitTokens.RADIUS_XS)
                .backgroundColor(this.store.palette.recessed)
                .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row({ space: 6 }) {
          if (
            this.resolvedStatus === 'running' ||
            this.resolvedStatus === 'awaiting_permission' ||
            this.resolvedStatus === 'failed'
          ) {
            Row()
              .width(6)
              .height(6)
              .borderRadius(3)
              .backgroundColor(this.statusDotColor(this.resolvedStatus))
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

        if (this.canFocusInMainStage && this.effectiveChildAgentId !== null) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_arrow_up_right'),
              iconSize: 14,
              iconColor: this.store.palette.iconPrimary
            })
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText($r('app.string.overview_focusSession'))
          .onClick(() => {
            if (this.effectiveChildAgentId !== null && this.tab.hostId.trim().length > 0) {
              this.store.openSessionFromDeepLink(this.tab.hostId.trim(), this.effectiveChildAgentId, '');
            }
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.subagent_refresh_a11y'))
        .onClick(() => {
          this.manualRefresh();
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .border({ width: { bottom: OrbitTokens.HAIRLINE }, color: this.store.palette.hairline })
      .alignItems(VerticalAlign.Center)

      // Unified Main-Stage Conversation Stream (identical StageRowItemView across main & subagents)
      if (!this.hasDisplayRows) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          if (this.providerEmptyPrompt.length > 0) {
            Text(this.providerEmptyPrompt)
              .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
              .wordBreak(WordBreak.BREAK_WORD)
              .copyOption(CopyOptions.LocalDevice)
              .width('100%')
              .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
          } else {
            if (this.resolvedStatus === 'running') {
              OrbitSpinner({ spinnerSize: 18, tone: 'muted' })
            } else {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_users'),
                iconSize: 26,
                iconColor: this.store.palette.fgMuted
              })
            }
            Text(
              this.resolvedStatus === 'running'
                ? $r('app.string.stage_working')
                : $r('app.string.subagent_empty_events')
            )
              .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
              .textAlign(TextAlign.Center)
          }
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        .alignItems(HorizontalAlign.Center)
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
              : Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp),
            allowInterrupt: this.effectiveChildAgentId !== null,
            crewHostId: this.effectiveChildAgentId !== null ? this.effectiveHostId : this.directParentHostId,
            crewAgentId: this.effectiveChildAgentId !== null ? this.effectiveChildAgentId : this.directParentAgentId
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
          scopedCwd: this.effectiveScopedCwd
        })
        StickyDecisionDock({
          scopedSession: this.boundSession,
          scopedHostId: this.tab.hostId.trim(),
          scopedAgentId: this.effectiveChildAgentId,
          scopedCwd: this.effectiveScopedCwd
        })
      } else if (this.parentFallbackSession !== null) {
        // Desktop parity: active provider-native subagents surface their direct parent's pending gates.
        PlanReviewCard({
          scopedSession: this.parentFallbackSession,
          scopedHostId: this.directParentHostId,
          scopedAgentId: this.directParentAgentId,
          scopedCwd: this.effectiveScopedCwd
        })
        StickyDecisionDock({
          scopedSession: this.parentFallbackSession,
          scopedHostId: this.directParentHostId,
          scopedAgentId: this.directParentAgentId,
          scopedCwd: this.effectiveScopedCwd
        })
      }

      if (this.effectiveChildAgentId !== null) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          TextInput({ placeholder: $r('app.string.subagent_steer_placeholder'), text: this.steerText })
            .attributeModifier(
              orbitInputSubhead(
                this.store.palette.fgPrimary,
                this.store.palette.fgMuted,
                this.store.palette.recessed
              )
            )
            .height(OrbitTokens.HIT_COMPACT)
            .borderRadius(OrbitTokens.RADIUS_XL)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .layoutWeight(1)
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string) => {
              this.steerText = val;
            })
            .onSubmit(() => {
              this.submitSteer();
            })

          Button($r('app.string.subagent_steer_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
            .height(OrbitTokens.HIT_COMPACT)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .enabled(this.steerText.trim().length > 0)
            .onClick(() => {
              this.submitSteer();
            })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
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
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  aboutToAppear(): void {
    this.rebindPeer();
  }

  aboutToDisappear(): void {
    this.unpinPeerSession();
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

  private get effectiveScopedCwd(): string {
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
    this.draftMsg = '';
    this.boundSession = null;

    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (host.length === 0 || agent.length === 0) {
      return;
    }
    const bound = this.store.bindScopedManagedSession(host, agent);
    this.boundSession = bound;
    if (bound !== null) {
      this.pinnedSessionKey = bound.key;
      this.store.stageStore.pinSession(bound.key);
    }
    syncManagedSessionActiveTurn(this.boundSession, this.peerAgentCard);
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

  private sendToPeer(): void {
    const clean = this.draftMsg.trim();
    const targetHost = this.tab.hostId.trim();
    const targetAgent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (clean.length === 0 || targetHost.length === 0 || targetAgent.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    if (this.store.steerScopedAgent(targetHost, targetAgent, clean)) {
      this.draftMsg = '';
    }
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          if (!this.compactSheetMode) {
            Text(this.tab.title)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text($r('app.string.peer_header_meta', resolveFriendlyHostLabel(this.store, this.tab.hostId)))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.tab.agentId !== null && this.tab.agentId.length > 0) {
          Button($r('app.string.peer_focus_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              if (this.tab.agentId !== null && this.tab.hostId.length > 0) {
                this.store.openSessionFromDeepLink(this.tab.hostId, this.tab.agentId, '');
              }
            })
        }
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .border({ width: { bottom: OrbitTokens.HAIRLINE }, color: this.store.palette.hairline })
      .alignItems(VerticalAlign.Center)

      if (!this.hasPeerRows || this.boundSession === null) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          Text($r('app.string.peer_empty_messages'))
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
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
            bottomInsetVp: OrbitTokens.SPACE_MD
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
          scopedCwd: this.effectiveScopedCwd
        })
        StickyDecisionDock({
          scopedSession: this.boundSession,
          scopedHostId: this.tab.hostId.trim(),
          scopedAgentId: this.tab.agentId.trim(),
          scopedCwd: this.effectiveScopedCwd
        })
      }

      Row({ space: OrbitTokens.SPACE_XS }) {
        TextInput({ placeholder: $r('app.string.peer_message_placeholder'), text: this.draftMsg })
          .attributeModifier(
            orbitInputSubhead(
              this.store.palette.fgPrimary,
              this.store.palette.fgMuted,
              this.store.palette.recessed
            )
          )
          .height(OrbitTokens.HIT_COMPACT)
          .borderRadius(OrbitTokens.RADIUS_XL)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .layoutWeight(1)
          .onFocus(() => {
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur(() => {
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string) => {
            this.draftMsg = val;
          })
          .onSubmit(() => {
            this.sendToPeer();
          })

        Button($r('app.string.action_send'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
          .height(OrbitTokens.HIT_COMPACT)
          .padding({ left: 14, right: 14 })
          .enabled(this.draftMsg.trim().length > 0)
          .onClick(() => {
            this.sendToPeer();
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_XS,
        bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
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
  @Local private paStore: OrbitPersonalAgentStore = orbitRuntime().personalAgentStore;

  private loadSeq: number = 0;

  aboutToAppear(): void {
    this.store.refreshPersonalAgentBriefing(false);
    this.refreshScopedBriefing();
  }

  @Monitor('tab', 'scopeKey', 'store.panelDataRevision', 'fleetStore.fleetRevision', 'paStore.briefing')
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
  get hostHeaderLabel(): string {
    if (this.scopedBriefing !== null && this.scopedBriefing.hosts.length > 0) {
      const name = this.scopedBriefing.hosts[0].name.trim();
      if (name.length > 0) {
        return name;
      }
    }
    return resolveFriendlyHostLabel(this.store, this.boundHostId);
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          if (!this.compactSheetMode) {
            Text($r('app.string.briefing_tab_header', this.hostHeaderLabel))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else {
            Text(this.hostHeaderLabel)
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text(
            $r(
              'app.string.briefing_tab_counts',
              this.scopedDecisions.length,
              this.scopedBriefing?.counts.running ?? 0,
              this.scopedBriefing?.counts.done_recent ?? 0
            )
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.action_refresh'))
        .onClick(() => {
          this.store.refreshPersonalAgentBriefing(true);
          this.refreshScopedBriefing();
        })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      if (this.scopedDecisions.length === 0 && this.scopedWorkers.length === 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          OrbitIcon({
            icon: $r('app.media.ic_lucide_circle_check'),
            iconSize: 26,
            iconColor: this.store.palette.statusDirect
          })
          Text($r('app.string.briefing_tab_all_clear'))
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
            .textAlign(TextAlign.Center)
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          if (this.scopedDecisions.length > 0) {
            ForEach(
              this.scopedDecisions,
              (item: BriefingDecisionDto) => {
                ListItem() {
                  Column({ space: OrbitTokens.SPACE_XS }) {
                    Text(item.agent_title.length > 0 ? item.agent_title : item.kind)
                      .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${item.host_name} · ${item.summary}`)
                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
                  .alignItems(HorizontalAlign.Start)
                  .onClick(() => {
                    if (
                      item.host_id === this.boundHostId &&
                      (this.boundAgentId.length === 0 || item.agent_id === this.boundAgentId)
                    ) {
                      this.store.openSessionFromDeepLink(item.host_id, item.agent_id, 'permission_required');
                    }
                  })
                }
              },
              (item: BriefingDecisionDto): string => `sb_dec_${this.boundHostId}_${item.key}`
            )
          }

          if (this.scopedWorkers.length > 0) {
            ListItem() {
              Text($r('app.string.briefing_tab_workers_section', this.scopedWorkers.length))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                .padding({ top: this.scopedDecisions.length > 0 ? OrbitTokens.SPACE_XS : 0 })
            }
            ForEach(
              this.scopedWorkers,
              (worker: BriefingWorkerDto) => {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row()
                      .width(8)
                      .height(8)
                      .borderRadius(4)
                      .backgroundColor(
                        worker.state === 'running'
                          ? this.store.palette.accentPrimary
                          : (worker.state === 'awaiting'
                            ? this.store.palette.statusWarning
                            : (worker.state === 'error'
                              ? this.store.palette.statusDanger
                              : this.store.palette.statusDirect))
                      )
                    Column({ space: 2 }) {
                      Text(worker.title.trim().length > 0 ? worker.title.trim() : worker.agent_id)
                        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      if (worker.step_preview.trim().length > 0 || worker.host_name.trim().length > 0) {
                        Text(
                          worker.step_preview.trim().length > 0
                            ? `${worker.host_name} · ${worker.step_preview.trim()}`
                            : worker.host_name
                        )
                          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
                  .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
                  .alignItems(VerticalAlign.Center)
                  .onClick(() => {
                    this.store.openSessionFromDeepLink(worker.host_id, worker.agent_id, '');
                  })
                }
              },
              (worker: BriefingWorkerDto): string => `sb_wrk_${worker.host_id}_${worker.agent_id}_${worker.state}`
            )
          }
        }
        .width('100%')
        .layoutWeight(1)
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}
