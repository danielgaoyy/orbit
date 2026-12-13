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
import { StickyDecisionDock } from '../stage/StickyDecisionDock';


export const SCOPED_STEER_INPUT_MOD: OrbitInputModifier = orbitInputSubhead(
  ORBIT_COLOR.fgPrimary,
  ORBIT_COLOR.fgMuted,
  ORBIT_COLOR.recessed
);

export function computeScopedGateMaxCardHeightVp(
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

export interface ScopedBriefingListItem {
  readonly key: string;
  readonly kind: string; // 'decision' | 'workers_header' | 'worker'
  readonly decision: BriefingDecisionDto | null;
  readonly worker: BriefingWorkerDto | null;
  readonly workersCount: number;
  readonly isFirstSection: boolean;
}

export const PROVIDER_SUBAGENT_HYDRATION_TIMEOUT_MS: number = 2500;
export const MANAGED_SUBAGENT_HYDRATION_TIMEOUT_MS: number = 2500;
export const MANAGED_STALE_TAIL_HOLD_MS: number = 450;
export const SUBAGENT_SPINNER_DELAY_MS: number = 120;
let cachedSubagentRevealTransition: TransitionEffect | null = null;

export function resolveSubagentRevealTransition(animate: boolean): TransitionEffect {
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

export function hasProviderTurnContent(turns: StageTurnDto[]): boolean {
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

export function isProjectedProviderPromptOnly(turns: StageTurnDto[], providerSubagentId: string): boolean {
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

export function resolveTabChildAgentId(tab: OrbitSidePanelTab): string {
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

export function resolveTabProviderSubagentId(tab: OrbitSidePanelTab): string {
  if (
    tab.providerSubagentId !== undefined &&
    tab.providerSubagentId !== null &&
    tab.providerSubagentId.trim().length > 0
  ) {
    return tab.providerSubagentId.trim();
  }
  return '';
}

export function resolveTabDirectParentHostId(tab: OrbitSidePanelTab): string {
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

export function resolveTabDirectParentAgentId(tab: OrbitSidePanelTab): string {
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

export function findMatchingSubagentEntry(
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

export function lookupSubagentEntryInScope(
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

export function findProviderSubagentDescriptor(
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

export function resolveFriendlyHostLabel(store: OrbitHarmonyStore, hostId: string): string {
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

export function syncManagedSessionActiveTurn(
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
