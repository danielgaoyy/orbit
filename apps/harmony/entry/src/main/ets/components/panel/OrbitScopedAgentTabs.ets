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

const PROVIDER_SUBAGENT_HYDRATION_TIMEOUT_MS: number = 2500;
const MANAGED_SUBAGENT_HYDRATION_TIMEOUT_MS: number = 2500;
const MANAGED_STALE_TAIL_HOLD_MS: number = 450;
const SUBAGENT_SPINNER_DELAY_MS: number = 120;
let cachedSubagentRevealTransition: TransitionEffect | null = null;

function resolveSubagentRevealTransition(animate: boolean): TransitionEffect {
  if (!animate) {
    return TransitionEffect.IDENTITY;
  }
  if (cachedSubagentRevealTransition === null) {
    cachedSubagentRevealTransition = TransitionEffect.asymmetric(
      TransitionEffect.OPACITY.animation({
        duration: 140,
        curve: Curve.EaseOut
      }),
      TransitionEffect.IDENTITY
    );
  }
  return cachedSubagentRevealTransition;
}

function hasProviderTurnContent(turns: StageTurnDto[]): boolean {
  for (let i = 0; i < turns.length; i++) {
    const turn = turns[i];
    if (
      turn.live_segments.length > 0 ||
      (turn.display_segments !== undefined && turn.display_segments !== null && turn.display_segments.length > 0) ||
      turn.folded_steps.length > 0 ||
      turn.terminal_reply !== null ||
      (turn.last_assistant_reply !== undefined && turn.last_assistant_reply !== null) ||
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

export interface OrbitSubagentTabAvatarState {
  readonly characterId: string;
  readonly seedKey: string;
  readonly status: string;
}

export function isIndividualSubagentTab(tab: OrbitSidePanelTab | null | undefined): boolean {
  return (
    tab !== null &&
    tab !== undefined &&
    tab.kind === 'subagent' &&
    !tab.tabId.startsWith('crew:')
  );
}

function resolveTabChildAgentId(tab: OrbitSidePanelTab): string {
  if (tab.childAgentId !== undefined && tab.childAgentId !== null && tab.childAgentId.trim().length > 0) {
    return tab.childAgentId.trim();
  }
  const hasProviderId =
    tab.providerSubagentId !== undefined &&
    tab.providerSubagentId !== null &&
    tab.providerSubagentId.trim().length > 0;
  if (!hasProviderId && tab.agentId !== null && tab.agentId.trim().length > 0) {
    return tab.agentId.trim();
  }
  return '';
}

function resolveTabProviderSubagentId(tab: OrbitSidePanelTab): string {
  if (
    tab.providerSubagentId !== undefined &&
    tab.providerSubagentId !== null &&
    tab.providerSubagentId.trim().length > 0
  ) {
    return tab.providerSubagentId.trim();
  }
  return '';
}

function resolveTabDirectParentHostId(tab: OrbitSidePanelTab): string {
  if (
    tab.directParentHostId !== undefined &&
    tab.directParentHostId !== null &&
    tab.directParentHostId.trim().length > 0
  ) {
    return tab.directParentHostId.trim();
  }
  if (tab.parentHostId !== null && tab.parentHostId.trim().length > 0) {
    return tab.parentHostId.trim();
  }
  return tab.hostId.trim();
}

function resolveTabDirectParentAgentId(tab: OrbitSidePanelTab): string {
  if (
    tab.directParentAgentId !== undefined &&
    tab.directParentAgentId !== null &&
    tab.directParentAgentId.trim().length > 0
  ) {
    return tab.directParentAgentId.trim();
  }
  if (
    tab.parentAgentId !== undefined &&
    tab.parentAgentId !== null &&
    tab.parentAgentId.trim().length > 0
  ) {
    return tab.parentAgentId.trim();
  }
  return '';
}

function findMatchingSubagentEntry(
  list: readonly SessionSubagentEntryDto[],
  lookupRootHost: string,
  lookupRootAgent: string,
  tabHostId: string,
  childAgentId: string,
  providerSubagentId: string,
  directParentHostId: string,
  directParentAgentId: string,
  subagentCallId: string
): SessionSubagentEntryDto | null {
  for (let i = 0; i < list.length; i += 1) {
    const sub = list[i];
    const subChild = sub.child_agent_id !== null ? sub.child_agent_id.trim() : '';
    if (childAgentId.length > 0) {
      const subActualHost = resolveSubagentActualHostId(sub, lookupRootHost);
      if (subChild === childAgentId && (tabHostId.length === 0 || subActualHost === tabHostId)) {
        return sub;
      }
      continue;
    }
    const subDirectHost = resolveSubagentDirectParentHostId(sub, lookupRootHost);
    const subDirectAgent = resolveSubagentDirectParentAgentId(sub, lookupRootAgent);
    const parentMatches =
      (directParentHostId.length === 0 || subDirectHost === directParentHostId) &&
      (directParentAgentId.length === 0 || subDirectAgent === directParentAgentId);
    if (!parentMatches) {
      continue;
    }
    if (providerSubagentId.length > 0) {
      const subProv = (
        sub.provider_subagent_id !== undefined && sub.provider_subagent_id !== null
      )
        ? sub.provider_subagent_id.trim()
        : '';
      if (subProv === providerSubagentId || (subChild.length === 0 && sub.id.trim() === providerSubagentId)) {
        return sub;
      }
    }
    if (subagentCallId.length > 0 && sub.id.trim() === subagentCallId) {
      return sub;
    }
  }
  return null;
}

function lookupSubagentEntryInScope(
  store: OrbitHarmonyStore,
  scopeHost: string,
  scopeAgent: string,
  tabHostId: string,
  childAgentId: string,
  providerSubagentId: string,
  directParentHostId: string,
  directParentAgentId: string,
  subagentCallId: string
): SessionSubagentEntryDto | null {
  if (scopeHost.length === 0 || scopeAgent.length === 0) {
    return null;
  }
  const sess = store.stageStore.getSession(scopeHost, scopeAgent);
  const _auxRev = sess !== null ? sess.auxRevision : 0;
  if (_auxRev < 0) {
    return null;
  }
  const activeSubs = store.getScopedSubagentsForSession(scopeHost, scopeAgent);
  const fromActive = findMatchingSubagentEntry(
    activeSubs,
    scopeHost,
    scopeAgent,
    tabHostId,
    childAgentId,
    providerSubagentId,
    directParentHostId,
    directParentAgentId,
    subagentCallId
  );
  if (fromActive !== null) {
    return fromActive;
  }
  const rawInsights = sess !== null && sess.insights !== null ? sess.insights.subagents : undefined;
  if (rawInsights !== undefined && rawInsights.length > 0) {
    return findMatchingSubagentEntry(
      rawInsights,
      scopeHost,
      scopeAgent,
      tabHostId,
      childAgentId,
      providerSubagentId,
      directParentHostId,
      directParentAgentId,
      subagentCallId
    );
  }
  return null;
}

function findProviderSubagentDescriptor(
  store: OrbitHarmonyStore,
  parentHostId: string,
  parentAgentId: string,
  providerSubagentId: string
): ProviderSubagentDescriptorDto | null {
  if (parentHostId.length === 0 || parentAgentId.length === 0 || providerSubagentId.length === 0) {
    return null;
  }
  const detail = store.getScopedHostDetail(parentHostId);
  const map = detail !== null ? detail.provider_subagents : undefined;
  const list = map !== undefined && map !== null ? map[parentAgentId] : undefined;
  if (list === undefined || list === null) {
    return null;
  }
  for (let i = 0; i < list.length; i += 1) {
    if (list[i].subagent_id === providerSubagentId) {
      return list[i];
    }
  }
  return null;
}

/**
 * Resolves a subagent panel tab's canonical animal portrait (`characterId` / `seedKey`)
 * and live/terminal status strictly from explicit `tab.*` metadata (zero global selection fallback).
 * Reuses `resolveCrewSubagentRowStatus` / `mapManagedSubagentCardStatus` / `mapProviderSubagentStatus`
 * so the compact sheet header, inline panel header, tab bar chip, and Crew list always agree.
 */
export function resolveSubagentTabAvatarState(
  store: OrbitHarmonyStore,
  tab: OrbitSidePanelTab,
  boundSession: OrbitStageSession | null = null
): OrbitSubagentTabAvatarState {
  // Touch observable @Trace revision counters unconditionally so ArkUI V2 tracks live updates.
  const _rev =
    store.fleetStore.hostDetailRevision +
    store.providerSubagentRevision +
    store.stageStore.activeAuxRevision +
    store.panelDataRevision +
    store.archivedSubagentKeys.length;
  const tabHostId = tab.hostId.trim();
  const childAgentId = resolveTabChildAgentId(tab);
  const providerSubagentId = resolveTabProviderSubagentId(tab);
  const subagentCallId = (tab.subagentCallId !== undefined && tab.subagentCallId !== null)
    ? tab.subagentCallId.trim()
    : '';
  const directParentHostId = resolveTabDirectParentHostId(tab);
  const directParentAgentId = resolveTabDirectParentAgentId(tab);
  const rootHostId = (tab.parentHostId !== null && tab.parentHostId.trim().length > 0)
    ? tab.parentHostId.trim()
    : directParentHostId;
  const rootAgentId = (
    tab.parentAgentId !== undefined &&
    tab.parentAgentId !== null &&
    tab.parentAgentId.trim().length > 0
  )
    ? tab.parentAgentId.trim()
    : directParentAgentId;

  const fallbackSeed = childAgentId.length > 0
    ? childAgentId
    : (providerSubagentId.length > 0
      ? providerSubagentId
      : (subagentCallId.length > 0
        ? subagentCallId
        : (tab.title.trim().length > 0 ? tab.title.trim() : 'subagent')));

  if (_rev < 0) {
    return { characterId: '', seedKey: fallbackSeed, status: 'idle' };
  }

  let matchedSub = lookupSubagentEntryInScope(
    store,
    rootHostId,
    rootAgentId,
    tabHostId,
    childAgentId,
    providerSubagentId,
    directParentHostId,
    directParentAgentId,
    subagentCallId
  );
  if (
    matchedSub === null &&
    (directParentHostId !== rootHostId || directParentAgentId !== rootAgentId)
  ) {
    matchedSub = lookupSubagentEntryInScope(
      store,
      directParentHostId,
      directParentAgentId,
      tabHostId,
      childAgentId,
      providerSubagentId,
      directParentHostId,
      directParentAgentId,
      subagentCallId
    );
  }

  const characterId = matchedSub !== null ? (matchedSub.avatar_slug ?? '').trim() : '';
  const seedKey = childAgentId.length > 0
    ? childAgentId
    : (providerSubagentId.length > 0
      ? providerSubagentId
      : (matchedSub !== null && matchedSub.id.trim().length > 0
        ? matchedSub.id.trim()
        : fallbackSeed));

  let status = 'idle';
  if (childAgentId.length > 0) {
    const childSession = boundSession ?? (
      tabHostId.length > 0 ? store.stageStore.getSession(tabHostId, childAgentId) : null
    );
    const _sessRev = childSession !== null ? childSession.revision : 0;
    const childCard = (tabHostId.length > 0
      ? store.findAgentCardOnHost(tabHostId, childAgentId)
      : null) ?? (_sessRev >= 0 && childSession !== null ? childSession.agent : null);
    if (matchedSub !== null) {
      status = resolveCrewSubagentRowStatus(matchedSub, childCard);
    } else if (childCard !== null) {
      status = mapManagedSubagentCardStatus(childCard, false);
    }
  } else if (providerSubagentId.length > 0) {
    const prov = findProviderSubagentDescriptor(
      store,
      directParentHostId,
      directParentAgentId,
      providerSubagentId
    );
    const wireLower = matchedSub !== null ? (matchedSub.status ?? '').trim().toLowerCase() : '';
    if (wireLower === 'denied') {
      status = 'failed';
    } else if (prov !== null) {
      status = mapProviderSubagentStatus(prov.status);
    } else if (matchedSub !== null) {
      status = resolveCrewSubagentRowStatus(matchedSub, null);
    }
  } else if (matchedSub !== null) {
    status = resolveCrewSubagentRowStatus(matchedSub, null);
  }

  return {
    characterId: characterId,
    seedKey: seedKey,
    status: status
  };
}

/**
 * Isolated reactive avatar wrapper for an individual subagent side-panel tab.
 * Re-renders strictly when this tab's avatar character or status changes.
 */
@ComponentV2
export struct OrbitSubagentTabAvatar {
  @Param @Require tab: OrbitSidePanelTab;
  @Param boundSession: OrbitStageSession | null = null;
  @Param avatarSize: number = 28;
  @Param showStatusBadge: boolean = true;
  @Param cutoutColor: ResourceColor = ORBIT_COLOR.canvas;
  @Param decorative: boolean = false;

  @Local private store: OrbitHarmonyStore = orbitRuntime();

  @Computed
  get avatarState(): OrbitSubagentTabAvatarState {
    return resolveSubagentTabAvatarState(this.store, this.tab, this.boundSession);
  }

  build() {
    OrbitSubagentAvatar({
      characterId: this.avatarState.characterId,
      seedKey: this.avatarState.seedKey,
      status: this.avatarState.status,
      avatarSize: this.avatarSize,
      showStatusBadge: this.showStatusBadge,
      cutoutColor: this.cutoutColor
    })
      .accessibilityLevel(this.decorative ? 'no-hide-descendants' : 'auto')
      .accessibilityDescription(resolveAgentListStatusResource(this.avatarState.status))
  }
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
 * - Surfaces Desktop-parity semantic context header (provider/model/effort, worktree/host chips, live status)
 *   and scoped `PlanReviewCard` + `StickyDecisionDock` (read-only transcript without bottom steer composer).
 */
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
@ComponentV2
export struct OrbitScopedPeerTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private boundSession: OrbitStageSession | null = null;
  @Local private awaitingPeerCatchup: boolean = false;
  @Local private showPeerHydrationSpinner: boolean = false;
  @Local private shouldAnimatePeerReveal: boolean = false;
  @Local private draftMsg: string = '';
  @Local private currentTargetKey: string = '';

  private loadSeq: number = 0;
  private lastTargetKey: string = '';
  private pinnedSessionKey: string = '';
  private peerHydrationTimerId: number = -1;
  private peerSpinnerTimerId: number = -1;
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
    this.clearPeerHydrationWait();
    this.clearRunningTickRegistration();
    this.store.shellStore.setTextInputFocused(false);
    this.unpinPeerSession();
  }

  private clearPeerHydrationWait(): void {
    if (this.peerHydrationTimerId !== -1) {
      clearTimeout(this.peerHydrationTimerId);
      this.peerHydrationTimerId = -1;
    }
    if (this.peerSpinnerTimerId !== -1) {
      clearTimeout(this.peerSpinnerTimerId);
      this.peerSpinnerTimerId = -1;
    }
    if (this.awaitingPeerCatchup) {
      this.awaitingPeerCatchup = false;
    }
    if (this.showPeerHydrationSpinner) {
      this.showPeerHydrationSpinner = false;
    }
  }

  private beginPeerHydrationWait(expectedSeq: number): void {
    this.clearPeerHydrationWait();
    this.awaitingPeerCatchup = true;
    this.shouldAnimatePeerReveal = true;
    this.peerSpinnerTimerId = setTimeout((): void => {
      this.peerSpinnerTimerId = -1;
      if (this.isAlive && this.loadSeq === expectedSeq && this.awaitingPeerCatchup) {
        this.showPeerHydrationSpinner = true;
      }
    }, SUBAGENT_SPINNER_DELAY_MS);
    this.peerHydrationTimerId = setTimeout((): void => {
      this.peerHydrationTimerId = -1;
      if (this.isAlive && this.loadSeq === expectedSeq) {
        this.clearPeerHydrationWait();
      }
    }, MANAGED_SUBAGENT_HYDRATION_TIMEOUT_MS);
  }

  private reconcilePeerHydrationState(card: AgentCardDto | null): void {
    const sess = this.boundSession;
    if (sess === null || sess.stageRows.length > 0) {
      this.clearPeerHydrationWait();
      return;
    }
    const isOnline = this.store.isHostOnlineForHydration(this.tab.hostId.trim());
    const expectsRemoteRows = isOnline && card !== null && card.latest_seq > 0;
    if (this.awaitingPeerCatchup && sess.revision > 0 && !expectsRemoteRows) {
      this.clearPeerHydrationWait();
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
    return `${this.boundSession.key}:${this.boundSession.revision}:${this.boundSession.commitRevision}`;
  }

  @Monitor('fleetStore.hostDetailRevision', 'boundSessionCommitKey')
  onPeerStateChanged(_mon: IMonitor): void {
    if (this.boundSession !== null) {
      const card = this.peerAgentCard;
      syncManagedSessionActiveTurn(this.boundSession, card);
      this.reconcilePeerHydrationState(card);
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
    this.clearPeerHydrationWait();
    this.shouldAnimatePeerReveal = false;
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
        const card = this.peerAgentCard;
        if (
          bound.stageRows.length === 0 &&
          this.store.isHostOnlineForHydration(host) &&
          (bound.revision === 0 || (card !== null && card.latest_seq > 0))
        ) {
          this.beginPeerHydrationWait(this.loadSeq);
        }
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
        if (this.awaitingPeerCatchup) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            if (this.showPeerHydrationSpinner) {
              Blank()
              OrbitSpinner({ spinnerSize: 18, tone: 'muted' })
              Text(
                this.isPeerRunning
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
        } else {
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
        }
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
        .transition(
          resolveSubagentRevealTransition(
            this.shouldAnimatePeerReveal && !this.store.shellStore.reducedMotion
          )
        )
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
          .enterKeyType(EnterKeyType.Send)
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
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  private tabMounted: boolean = false;

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `scoped_briefing:${this.scopeKey}`,
        focusCooldownMs: 12_000,
        pollIntervalMs: 30_000,
        shouldSkip: (): boolean => !this.tabMounted,
        onRevalidate: async (): Promise<void> => {
          this.refreshScopedBriefing();
          const host = this.tab.hostId.trim();
          if (host.length > 0) {
            await this.fleetStore.reloadHostAsync(host).catch((_err: Object): void => {});
          }
        }
      });
    }
    return this.autoRevalidate;
  }

  aboutToAppear(): void {
    this.tabMounted = true;
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.tabMounted = false;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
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
          bottom: 0
        })
        .contentEndOffset(
          this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_SM
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        )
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
