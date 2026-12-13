/**
 * Cross-Host Subagent Crew Projection, Passive Timeline Prewarmers,
 * Scoped Session Binding, Steering, and Fail-Closed Archive Store.
 *
 * Extracted from `OrbitHarmonyStore.ets`.
 */

import {
  isAgentBackgroundWaiting,
  isAgentForegroundRunning
} from '../../components/composer/ComposerDispatchLogic';
import { isAgentCardForegroundRunning } from '../../components/stage/StageActivityWaveLogic';
import { mapProviderSubagentStatus } from '../OrbitAgentDisplayModel';
import { OrbitCoreBridge } from '../OrbitCoreBridge';
import { OrbitHapticPreset } from '../OrbitDeviceBridge';
import { orbitLogWarn } from '../OrbitLogger';
import {
  AgentCardDto,
  HostDetailDto,
  isHostConnectionOnline,
  isSubagentSettledStatus,
  parseProviderSubagentTimelineJson,
  parseRfc3339Ms,
  ProviderSubagentDescriptorDto,
  resolveSubagentActualHostId,
  resolveSubagentDirectParentAgentId,
  resolveSubagentDirectParentHostId,
  SessionSubagentEntryDto,
  StageTurnDto,
  TimelineItemDto
} from '../OrbitTypes';
import { OrbitFleetStore } from './OrbitFleetStore';
import { OrbitShellStore } from './OrbitShellStore';
import { encodeSidePanelKeyTuple, OrbitSidePanelStore } from './OrbitSidePanelStore';
import { isScopeKeyForHost } from './OrbitStoreCacheEviction';
import {
  EMPTY_SUBAGENTS,
  OrbitSubagentBatchArchiveOutcome,
  OrbitTimelinePrewarmTarget,
  ScopedSubagentCacheEntry,
  ScopedSubtreeParentNode
} from './OrbitStoreContracts';
import { OrbitStageSession, OrbitStageStore } from './OrbitStageStore';

export interface OrbitSubagentCrewHost {
  getBridge(): OrbitCoreBridge | null;
  getFleetStore(): OrbitFleetStore;
  getStageStore(): OrbitStageStore;
  getSidePanelStore(): OrbitSidePanelStore;
  getShellStore(): OrbitShellStore;
  getSelectedHostId(): string;
  getSelectedAgentId(): string;
  getCurrentAgent(): AgentCardDto | null;
  isNewSessionDraft(): boolean;
  isAppInBackground(): boolean;
  isNetworkOffline(): boolean;
  getProviderSubagentRevision(): number;
  stageTailLimit(): number;
  findAgentCardOnHost(hostId: string, agentId: string): AgentCardDto | null;
  getScopedHostDetail(hostId: string): HostDetailDto | null;
  reloadHostAsync(hostId: string): void;
  refreshSidebarAsync(): void;
  bumpPanelDataRevision(): void;
  showToast(message: string, isError: boolean): void;
  triggerHapticPreset(preset: OrbitHapticPreset): void;
}

const SUBAGENT_TAP_DEDUPE_MS: number = 1500;
const CREW_PREWARM_MAX_PROVIDER_COUNT: number = 4;
const CREW_PREWARM_MAX_MANAGED_COUNT: number = 4;
const CREW_PREWARM_SETTLED_TTL_MS: number = 60000;
const SIDEBAR_PREWARM_DELAY_MS: number = 140;
const SIDEBAR_PREWARM_MAX_LOCAL_COUNT: number = 4;
const SIDEBAR_PREWARM_MAX_REMOTE_IDLE_COUNT: number = 3;
const SIDEBAR_PREWARM_REMOTE_TTL_MS: number = 60000;
const STAGE_SUBAGENT_PREWARM_DELAY_MS: number = 420;
const STAGE_SUBAGENT_PREWARM_MAX_PROVIDER_COUNT: number = 3;
const STAGE_SUBAGENT_PREWARM_MAX_MANAGED_COUNT: number = 3;
const STAGE_SUBAGENT_PREWARM_SETTLED_TTL_MS: number = 120000;
const SIDEBAR_REFRESH_AFTER_SWITCH_MS: number = 220;

@ObservedV2
export class OrbitSubagentCrewStore {
  @Trace public archivedSubagentKeys: string[] = [];

  private readonly archivedSubagentIndex: Set<string> = new Set<string>();
  private readonly archivedManagedMarkRevByKey: Map<string, number> = new Map<string, number>();
  private readonly scopedSubagentsCache: Map<string, ScopedSubagentCacheEntry> =
    new Map<string, ScopedSubagentCacheEntry>();
  private readonly recentScopedSubscribeAtMs: Map<string, number> = new Map<string, number>();
  private sidebarPrewarmTimerId: number = -1;
  private sidebarPrewarmGen: number = 0;
  private activeSubagentPrewarmTimerId: number = -1;
  private activeSubagentPrewarmGen: number = 0;
  private lastActiveSubagentPrewarmSig: string = '';
  private crewManagedPrewarmGen: number = 0;
  private deferredSidebarRefreshTimerId: number = -1;

  private readonly host: OrbitSubagentCrewHost;

  constructor(host: OrbitSubagentCrewHost) {
    this.host = host;
  }

  public dispose(): void {
    this.cancelDeferredSidebarRefresh();
    this.cancelSidebarSessionPrewarm();
    this.cancelActiveSessionSubagentPrewarm();
    this.crewManagedPrewarmGen += 1;
    this.scopedSubagentsCache.clear();
    this.recentScopedSubscribeAtMs.clear();
  }

  public onAppBackground(): void {
    this.cancelDeferredSidebarRefresh();
    this.cancelSidebarSessionPrewarm();
    this.cancelActiveSessionSubagentPrewarm();
    this.crewManagedPrewarmGen += 1;
  }

  public resetPrewarmCooldowns(): void {
    this.recentScopedSubscribeAtMs.clear();
    this.lastActiveSubagentPrewarmSig = '';
  }

  public onMemoryPressure(): void {
    this.scopedSubagentsCache.clear();
    this.recentScopedSubscribeAtMs.clear();
  }

  public evictHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    this.scopedSubagentsCache.clear();
    const subKeysToDelete: string[] = [];
    this.recentScopedSubscribeAtMs.forEach((_ts: number, k: string): void => {
      if (isScopeKeyForHost(k, cleanHost)) {
        subKeysToDelete.push(k);
      }
    });
    for (let i = 0; i < subKeysToDelete.length; i += 1) {
      this.recentScopedSubscribeAtMs.delete(subKeysToDelete[i]);
    }
    let archiveChanged = false;
    const archToDelete: string[] = [];
    this.archivedSubagentIndex.forEach((k: string): void => {
      if (isScopeKeyForHost(k, cleanHost)) {
        archToDelete.push(k);
      }
    });
    for (let i = 0; i < archToDelete.length; i += 1) {
      this.archivedSubagentIndex.delete(archToDelete[i]);
      this.archivedManagedMarkRevByKey.delete(archToDelete[i]);
      archiveChanged = true;
    }
    if (archiveChanged) {
      this.syncArchivedSubagentKeys();
    }
  }

  public clearArchivedSubagentLocalMark(hostId: string, agentId: string): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return;
    }
    const managedKey = encodeSidePanelKeyTuple(['managed_archive', cleanHost, cleanAgent]);
    let changed = this.archivedSubagentIndex.delete(managedKey);
    if (this.archivedSubagentIndex.delete(`managed::${cleanHost}::${cleanAgent}`)) {
      changed = true;
    }
    this.archivedManagedMarkRevByKey.delete(managedKey);
    const toRemove: string[] = [];
    const legacySuffix = `::${cleanHost}::${cleanAgent}`;
    this.archivedSubagentIndex.forEach((k: string): void => {
      if (k.endsWith(legacySuffix) && k.indexOf('::provider::') < 0) {
        toRemove.push(k);
      }
    });
    for (let i = 0; i < toRemove.length; i += 1) {
      this.archivedSubagentIndex.delete(toRemove[i]);
      changed = true;
    }
    if (changed) {
      this.syncArchivedSubagentKeys();
      this.host.bumpPanelDataRevision();
    }
  }

  public isSubagentArchivedLocally(
    rootHostId: string,
    rootAgentId: string,
    sub: SessionSubagentEntryDto
  ): boolean {
    const actualHost = resolveSubagentActualHostId(sub, rootHostId);
    const directParentHost = resolveSubagentDirectParentHostId(sub, rootHostId);
    const directParentAgent = resolveSubagentDirectParentAgentId(sub, rootAgentId);

    if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
      const cid = sub.child_agent_id.trim();
      const managedKey = encodeSidePanelKeyTuple(['managed_archive', actualHost, cid]);
      const card = this.host.findAgentCardOnHost(actualHost, cid);
      if (card !== null) {
        const archived = card.archived_at_rfc3339 !== undefined &&
          card.archived_at_rfc3339 !== null &&
          card.archived_at_rfc3339.length > 0;
        if (archived || card.status.state === 'closed') {
          return true;
        }
        const markedRev = this.archivedManagedMarkRevByKey.get(managedKey);
        if (markedRev !== undefined && this.host.getFleetStore().getHostDetailRevision(actualHost) > markedRev) {
          return false;
        }
      }
      if (
        this.archivedSubagentIndex.has(managedKey) ||
        this.archivedSubagentIndex.has(`managed::${actualHost}::${cid}`) ||
        this.archivedSubagentIndex.has(`${rootHostId}::${rootAgentId}::${actualHost}::${cid}`)
      ) {
        return true;
      }
      return false;
    }

    const provKey = (
      sub.provider_subagent_id !== undefined &&
      sub.provider_subagent_id !== null &&
      sub.provider_subagent_id.trim().length > 0
    )
      ? sub.provider_subagent_id.trim()
      : sub.id.trim();
    if (provKey.length > 0) {
      const providerKey = encodeSidePanelKeyTuple([
        'provider_archive',
        rootHostId,
        rootAgentId,
        directParentHost,
        directParentAgent,
        provKey
      ]);
      if (
        this.archivedSubagentIndex.has(providerKey) ||
        this.archivedSubagentIndex.has(
          `${rootHostId}::${rootAgentId}::provider::${directParentHost}::${directParentAgent}::${provKey}`
        )
      ) {
        return true;
      }
    }
    return false;
  }

  private deriveManagedSubagentLiveStatus(card: AgentCardDto, subStatus: string = ''): string {
    const lowerSub = subStatus.trim().toLowerCase();
    if (lowerSub === 'denied') {
      return 'denied';
    }
    const cardState = (card.status?.state ?? '').trim().toLowerCase();
    if (card.is_awaiting_permission || cardState === 'awaiting_permission') {
      return 'awaiting_permission';
    }
    if (cardState === 'error' || cardState === 'crashed' || cardState === 'failed') {
      return 'failed';
    }
    if (cardState === 'closed') {
      return 'canceled';
    }
    const wakeupWaiting =
      cardState === 'waiting' ||
      (cardState === 'autonomous_wakeup' &&
        typeof card.status?.source === 'string' &&
        card.status.source.trim().startsWith('waiting:'));
    const fgRunning =
      !wakeupWaiting &&
      (typeof card.is_foreground_running === 'boolean'
        ? card.is_foreground_running
        : isAgentForegroundRunning(card.is_running, card.has_background_tasks, card.status_label) ||
          cardState === 'initializing');
    const inFlightAsync =
      wakeupWaiting ||
      card.is_background_waiting === true ||
      card.has_running_subagents === true ||
      card.has_armed_timers === true ||
      card.has_pending_async_work === true ||
      isAgentBackgroundWaiting(card.has_background_tasks, card.status_label);
    if (fgRunning || inFlightAsync) {
      return 'running';
    }
    const lowerLabel = (card.status_label ?? '').trim().toLowerCase();
    if (
      lowerSub === 'failed' ||
      lowerSub === 'error' ||
      lowerLabel.includes('error') ||
      lowerLabel.includes('fail')
    ) {
      return 'failed';
    }
    if (
      lowerSub === 'canceled' ||
      lowerSub === 'cancelled' ||
      lowerLabel.includes('cancel') ||
      lowerLabel.includes('interrupt') ||
      lowerLabel.includes('stopped') ||
      lowerLabel.includes('closed')
    ) {
      return 'canceled';
    }
    if (
      card.latest_seq > 0 ||
      lowerSub === 'running' ||
      lowerSub === 'working' ||
      lowerSub === 'streaming' ||
      lowerSub === 'initializing' ||
      lowerSub === 'awaiting_permission' ||
      lowerSub === 'completed' ||
      lowerSub === 'done' ||
      lowerSub === 'succeeded'
    ) {
      return 'completed';
    }
    return 'idle';
  }

  private findProviderSubagentDescriptorForParent(
    parentHostId: string,
    parentAgentId: string,
    providerSubagentId: string
  ): ProviderSubagentDescriptorDto | null {
    const cleanHost = parentHostId.trim();
    const cleanParent = parentAgentId.trim();
    const cleanSubId = providerSubagentId.trim();
    if (cleanHost.length === 0 || cleanParent.length === 0 || cleanSubId.length === 0) {
      return null;
    }
    const detail = this.host.getFleetStore().getCachedHostDetail(cleanHost);
    const map = detail !== null ? detail.provider_subagents : undefined;
    const list = map !== undefined && map !== null ? map[cleanParent] : undefined;
    if (list === undefined || list === null) {
      return null;
    }
    for (let i = 0; i < list.length; i += 1) {
      if (list[i].subagent_id.trim() === cleanSubId) {
        return list[i];
      }
    }
    return null;
  }

  private resolveDescendantDepthFromScope(
    candidateHostId: string,
    candidateCard: AgentCardDto,
    targetHostId: string,
    targetAgentId: string
  ): number {
    let curHost = candidateHostId.trim();
    let curCard: AgentCardDto | null = candidateCard;
    const visited: Set<string> = new Set<string>();
    visited.add(`${curHost}::${candidateCard.agent_id}`);
    for (let depth = 1; depth <= 8 && curCard !== null; depth += 1) {
      const parentAgent =
        curCard.parent_agent_id !== null ? curCard.parent_agent_id.trim() : '';
      if (parentAgent.length === 0) {
        return 0;
      }
      const parentHost = (
        curCard.parent_host_id !== undefined &&
        curCard.parent_host_id !== null &&
        curCard.parent_host_id.trim().length > 0
      )
        ? curCard.parent_host_id.trim()
        : curHost;
      if (parentHost === targetHostId && parentAgent === targetAgentId) {
        return depth;
      }
      const visitKey = `${parentHost}::${parentAgent}`;
      if (visited.has(visitKey)) {
        return 0;
      }
      visited.add(visitKey);
      curHost = parentHost;
      curCard = this.host.findAgentCardOnHost(parentHost, parentAgent);
    }
    return 0;
  }

  public isSessionFocusedOnMainStage(hostId: string, agentId: string): boolean {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return false;
    }
    return this.host.getSelectedHostId() === cleanHost && this.host.getSelectedAgentId() === cleanAgent;
  }

  public getScopedSubagentsForSession(hostId: string, agentId: string): SessionSubagentEntryDto[] {
    const cleanRootHost = hostId.trim();
    const cleanRootAgent = agentId.trim();
    if (cleanRootHost.length === 0 || cleanRootAgent.length === 0) {
      return EMPTY_SUBAGENTS;
    }
    const fleetStore = this.host.getFleetStore();
    const stageStore = this.host.getStageStore();
    const hostRev = fleetStore.hostDetailRevision;
    const provRev = this.host.getProviderSubagentRevision();
    const archLen = this.archivedSubagentKeys.length;
    const sess = stageStore.getSession(cleanRootHost, cleanRootAgent);
    const sessRev = sess !== null ? sess.revision : -1;
    const sessTurnKey = sess !== null ? sess.activeTurnKey : '';
    const cacheKey = `${cleanRootHost}::${cleanRootAgent}`;
    const cacheSig = `${hostRev}|${provRev}|${archLen}|${sessRev}|${sessTurnKey}`;
    const cached = this.scopedSubagentsCache.get(cacheKey);
    if (cached !== undefined && cached.sig === cacheSig) {
      return cached.entries;
    }
    const rawList: SessionSubagentEntryDto[] = (
      sess !== null &&
      sess.insights !== null &&
      sess.insights.subagents !== undefined
    )
      ? sess.insights.subagents
      : EMPTY_SUBAGENTS;

    const rootCard = this.host.findAgentCardOnHost(cleanRootHost, cleanRootAgent) ?? sess?.agent ?? null;
    const rootHasActiveTurn = sess !== null && sess.activeTurnKey.length > 0;
    const rootIsActive =
      rootHasActiveTurn ||
      (rootCard !== null &&
        (isAgentCardForegroundRunning(rootCard) ||
          rootCard.is_awaiting_permission ||
          rootCard.status.state === 'awaiting_permission' ||
          rootCard.is_background_waiting === true ||
          rootCard.has_running_subagents === true ||
          rootCard.has_armed_timers === true ||
          rootCard.has_pending_async_work === true ||
          isAgentBackgroundWaiting(rootCard.has_background_tasks, rootCard.status_label)));
    const rootParentSettled = !rootIsActive && (rootCard !== null || sess !== null);

    const result: SessionSubagentEntryDto[] = [];
    const seenChildKeys: Set<string> = new Set<string>();
    const seenProviderKeys: Set<string> = new Set<string>();
    const subtreeParentKeys: Set<string> = new Set<string>();
    const subtreeParents: ScopedSubtreeParentNode[] = [
      { hostId: cleanRootHost, agentId: cleanRootAgent, depth: 0 }
    ];
    subtreeParentKeys.add(`${cleanRootHost}::${cleanRootAgent}`);

    const registerSubtreeParent = (pHost: string, pAgent: string, pDepth: number): void => {
      const key = `${pHost}::${pAgent}`;
      if (!subtreeParentKeys.has(key)) {
        subtreeParentKeys.add(key);
        subtreeParents.push({ hostId: pHost, agentId: pAgent, depth: pDepth });
      }
    };

    for (let i = 0; i < rawList.length; i += 1) {
      const sub = rawList[i];
      if (this.isSubagentArchivedLocally(cleanRootHost, cleanRootAgent, sub)) {
        continue;
      }
      const directParentHost = resolveSubagentDirectParentHostId(sub, cleanRootHost);
      const directParentAgent = resolveSubagentDirectParentAgentId(sub, cleanRootAgent);
      const rawProvId =
        sub.provider_subagent_id !== undefined && sub.provider_subagent_id !== null
          ? sub.provider_subagent_id.trim()
          : '';
      if (rawProvId.length > 0) {
        seenProviderKeys.add(`${directParentHost}::${directParentAgent}::${rawProvId}`);
      }

      if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
        const actualHost = resolveSubagentActualHostId(sub, cleanRootHost);
        const childId = sub.child_agent_id.trim();
        const childKey = `${actualHost}::${childId}`;
        seenChildKeys.add(childKey);
        const card = this.host.findAgentCardOnHost(actualHost, childId);
        if (card !== null) {
          const isCardArchived =
            card.archived_at_rfc3339 !== undefined &&
            card.archived_at_rfc3339 !== null &&
            card.archived_at_rfc3339.trim().length > 0;
          if (isCardArchived || card.status.state === 'closed') {
            continue;
          }
          const subDepth = sub.depth !== undefined && sub.depth > 0 ? sub.depth : 1;
          registerSubtreeParent(actualHost, childId, subDepth);
          const derivedStatus = this.deriveManagedSubagentLiveStatus(card, sub.status);
          result.push({
            id: sub.id,
            role: sub.role,
            prompt_preview: sub.prompt_preview,
            status: derivedStatus,
            child_agent_id: childId,
            provider_subagent_id: sub.provider_subagent_id ?? null,
            last_seq: Math.max(sub.last_seq, card.latest_seq),
            host_id: actualHost,
            host_name: sub.host_name ?? null,
            parent_agent_id: directParentAgent,
            parent_host_id: directParentHost,
            depth: sub.depth,
            lineage: sub.lineage,
            avatar_slug: sub.avatar_slug ?? null,
            provider: card.provider,
            model: card.model ?? sub.model ?? null,
            updated_at_ms: sub.updated_at_ms ?? null
          });
          continue;
        }
        if (
          childId.startsWith('ag_') &&
          rootParentSettled &&
          !isSubagentSettledStatus(sub.status)
        ) {
          result.push({
            id: sub.id,
            role: sub.role,
            prompt_preview: sub.prompt_preview,
            status: 'completed',
            child_agent_id: childId,
            provider_subagent_id: sub.provider_subagent_id ?? null,
            last_seq: sub.last_seq,
            host_id: actualHost,
            host_name: sub.host_name ?? null,
            parent_agent_id: directParentAgent,
            parent_host_id: directParentHost,
            depth: sub.depth,
            lineage: sub.lineage,
            avatar_slug: sub.avatar_slug ?? null,
            provider: sub.provider ?? null,
            model: sub.model ?? null,
            updated_at_ms: sub.updated_at_ms ?? null
          });
          continue;
        }
      } else if (rawProvId.length > 0) {
        const desc = this.findProviderSubagentDescriptorForParent(
          directParentHost,
          directParentAgent,
          rawProvId
        );
        if (desc !== null) {
          const liveStatus = mapProviderSubagentStatus(desc.status);
          const descUpdatedMs = parseRfc3339Ms(desc.updated_at);
          result.push({
            id: sub.id,
            role: sub.role.trim().length > 0 ? sub.role : desc.title,
            prompt_preview: sub.prompt_preview.trim().length > 0
              ? sub.prompt_preview
              : (desc.subtitle ?? ''),
            status: liveStatus !== 'idle' ? liveStatus : sub.status,
            child_agent_id: null,
            provider_subagent_id: rawProvId,
            last_seq: sub.last_seq,
            host_id: resolveSubagentActualHostId(sub, directParentHost),
            host_name: sub.host_name ?? null,
            parent_agent_id: directParentAgent,
            parent_host_id: directParentHost,
            depth: sub.depth,
            lineage: sub.lineage,
            avatar_slug: sub.avatar_slug ?? null,
            provider: sub.provider ?? null,
            model: desc.model ?? sub.model ?? null,
            updated_at_ms: descUpdatedMs > 0 ? descUpdatedMs : (sub.updated_at_ms ?? null)
          });
          continue;
        }
      }
      result.push(sub);
    }

    const hostIds = fleetStore.getAllCachedHostIds();
    for (let hIdx = 0; hIdx < hostIds.length; hIdx += 1) {
      const candidateHostId = hostIds[hIdx];
      const detail = fleetStore.getCachedHostDetail(candidateHostId);
      if (detail === null) {
        continue;
      }
      for (let i = 0; i < detail.agents.length; i += 1) {
        const ag = detail.agents[i];
        if (ag.parent_agent_id === null || ag.parent_agent_id.trim().length === 0) {
          continue;
        }
        const archived = ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.trim().length > 0;
        if (archived || ag.status.state === 'closed') {
          continue;
        }
        const childKey = `${candidateHostId}::${ag.agent_id}`;
        if (seenChildKeys.has(childKey)) {
          continue;
        }
        const relDepth = this.resolveDescendantDepthFromScope(
          candidateHostId,
          ag,
          cleanRootHost,
          cleanRootAgent
        );
        if (relDepth <= 0) {
          continue;
        }
        const directParentHost = (
          ag.parent_host_id !== undefined &&
          ag.parent_host_id !== null &&
          ag.parent_host_id.trim().length > 0
        )
          ? ag.parent_host_id.trim()
          : candidateHostId;
        const statusSlug = this.deriveManagedSubagentLiveStatus(ag, '');
        const entry: SessionSubagentEntryDto = {
          id: ag.agent_id,
          role: ag.title.trim().length > 0 ? ag.title.trim() : ag.provider_label,
          prompt_preview: ag.status_label,
          status: statusSlug,
          child_agent_id: ag.agent_id,
          provider_subagent_id: null,
          last_seq: ag.latest_seq,
          host_id: candidateHostId,
          host_name: detail.host.display_name,
          parent_agent_id: ag.parent_agent_id,
          parent_host_id: directParentHost,
          depth: relDepth,
          avatar_slug: null,
          provider: ag.provider,
          model: ag.model ?? null,
          updated_at_ms: null
        };
        if (this.isSubagentArchivedLocally(cleanRootHost, cleanRootAgent, entry)) {
          continue;
        }
        seenChildKeys.add(childKey);
        registerSubtreeParent(candidateHostId, ag.agent_id, relDepth);
        result.push(entry);
      }
    }

    for (let pIdx = 0; pIdx < subtreeParents.length; pIdx += 1) {
      const pNode = subtreeParents[pIdx];
      const detail = fleetStore.getCachedHostDetail(pNode.hostId);
      const map = detail !== null ? detail.provider_subagents : undefined;
      const list = map !== undefined && map !== null ? map[pNode.agentId] : undefined;
      if (detail === null || list === undefined || list === null || list.length === 0) {
        continue;
      }
      const parentCard = this.host.findAgentCardOnHost(pNode.hostId, pNode.agentId);
      for (let i = 0; i < list.length; i += 1) {
        const desc = list[i];
        const subId = desc.subagent_id.trim();
        if (subId.length === 0) {
          continue;
        }
        const provKey = `${pNode.hostId}::${pNode.agentId}::${subId}`;
        if (seenProviderKeys.has(provKey) || seenChildKeys.has(`${pNode.hostId}::${subId}`)) {
          continue;
        }
        const descStatus = mapProviderSubagentStatus(desc.status);
        const updatedMs = parseRfc3339Ms(desc.updated_at);
        const entry: SessionSubagentEntryDto = {
          id: subId,
          role: desc.title.trim().length > 0 ? desc.title.trim() : subId,
          prompt_preview: (desc.subtitle ?? '').trim(),
          status: descStatus,
          child_agent_id: null,
          provider_subagent_id: subId,
          last_seq: 0,
          host_id: pNode.hostId,
          host_name: detail.host.display_name,
          parent_agent_id: pNode.agentId,
          parent_host_id: pNode.hostId,
          depth: pNode.depth + 1,
          avatar_slug: null,
          provider: parentCard !== null ? parentCard.provider : null,
          model: desc.model ?? null,
          updated_at_ms: updatedMs > 0 ? updatedMs : null
        };
        if (this.isSubagentArchivedLocally(cleanRootHost, cleanRootAgent, entry)) {
          continue;
        }
        seenProviderKeys.add(provKey);
        result.push(entry);
      }
    }

    if (this.scopedSubagentsCache.size >= 32) {
      this.scopedSubagentsCache.clear();
    }
    this.scopedSubagentsCache.set(cacheKey, {
      sig: cacheSig,
      entries: result
    });
    return result;
  }

  public isHostOnlineForHydration(hostId: string): boolean {
    const cleanHost = hostId.trim();
    if (this.host.isNetworkOffline() || cleanHost.length === 0) {
      return false;
    }
    const detail = this.host.getScopedHostDetail(cleanHost);
    if (detail !== null) {
      return isHostConnectionOnline(detail.host.connection_state);
    }
    const list = this.host.getFleetStore().hosts;
    for (let i = 0; i < list.length; i += 1) {
      if (list[i].host_id === cleanHost) {
        return isHostConnectionOnline(list[i].connection_state);
      }
    }
    return false;
  }

  private tryClaimScopedSubscribe(key: string, minIntervalMs: number, force: boolean): boolean {
    const now = Date.now();
    if (!force) {
      const prev = this.recentScopedSubscribeAtMs.get(key);
      if (prev !== undefined && now - prev < minIntervalMs) {
        return false;
      }
    }
    if (this.recentScopedSubscribeAtMs.size >= 128) {
      this.recentScopedSubscribeAtMs.clear();
    }
    this.recentScopedSubscribeAtMs.set(key, now);
    return true;
  }

  public prewarmSubagentTimelineOnTap(
    actualChildHost: string,
    managedChildId: string | null,
    directParentHost: string,
    directParentAgent: string,
    providerSubId: string | null
  ): void {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return;
    }
    if (managedChildId !== null && managedChildId.trim().length > 0 && actualChildHost.trim().length > 0) {
      if (this.isHostOnlineForHydration(actualChildHost)) {
        this.bindScopedManagedSession(actualChildHost, managedChildId, false);
      }
      return;
    }
    const cleanHost = directParentHost.trim();
    const cleanParent = directParentAgent.trim();
    const cleanSub = providerSubId !== null ? providerSubId.trim() : '';
    if (
      cleanHost.length === 0 ||
      cleanParent.length === 0 ||
      cleanSub.length === 0 ||
      !this.isHostOnlineForHydration(cleanHost)
    ) {
      return;
    }
    const key = `prov::${cleanHost}::${cleanParent}::${cleanSub}`;
    if (!this.tryClaimScopedSubscribe(key, SUBAGENT_TAP_DEDUPE_MS, false)) {
      return;
    }
    try {
      bridge.openProviderSubagentTimeline(cleanHost, cleanParent, cleanSub);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'prewarmSubagentTimelineOnTap failed', err as Object);
    }
  }

  public cancelDeferredSidebarRefresh(): void {
    if (this.deferredSidebarRefreshTimerId !== -1) {
      clearTimeout(this.deferredSidebarRefreshTimerId);
      this.deferredSidebarRefreshTimerId = -1;
    }
  }

  public scheduleDeferredSidebarRefresh(): void {
    this.cancelDeferredSidebarRefresh();
    this.deferredSidebarRefreshTimerId = setTimeout((): void => {
      this.deferredSidebarRefreshTimerId = -1;
      if (!this.host.isAppInBackground()) {
        this.host.refreshSidebarAsync();
      }
    }, SIDEBAR_REFRESH_AFTER_SWITCH_MS);
  }

  public cancelSidebarSessionPrewarm(): void {
    this.sidebarPrewarmGen += 1;
    if (this.sidebarPrewarmTimerId !== -1) {
      clearTimeout(this.sidebarPrewarmTimerId);
      this.sidebarPrewarmTimerId = -1;
    }
  }

  public scheduleSidebarSessionPrewarm(): void {
    this.cancelSidebarSessionPrewarm();
    if (this.host.getBridge() === null || this.host.isAppInBackground()) {
      return;
    }
    const gen = this.sidebarPrewarmGen;
    this.sidebarPrewarmTimerId = setTimeout((): void => {
      this.sidebarPrewarmTimerId = -1;
      if (gen !== this.sidebarPrewarmGen || this.host.isAppInBackground() || this.host.getBridge() === null) {
        return;
      }
      const shellStore = this.host.getShellStore();
      if (shellStore.breakpoint === 'sm' && !shellStore.sidebarOpen) {
        return;
      }
      const rows = this.host.getFleetStore().sidebarRows;
      if (rows.length === 0) {
        return;
      }
      const stageStore = this.host.getStageStore();
      const targets: OrbitTimelinePrewarmTarget[] = [];
      const seenKeys: Set<string> = new Set<string>();
      let remoteBudget = SIDEBAR_PREWARM_MAX_REMOTE_IDLE_COUNT;
      for (
        let i = 0;
        i < rows.length && targets.length < SIDEBAR_PREWARM_MAX_LOCAL_COUNT;
        i += 1
      ) {
        const row = rows[i];
        if (row.kind !== 'conv' || row.conv === null) {
          continue;
        }
        const hostId = row.conv.host_id.trim();
        const agent = row.conv.agent;
        const agentId = agent.agent_id.trim();
        if (hostId.length === 0 || agentId.length === 0 || agentId.startsWith('opt_')) {
          continue;
        }
        if (
          !this.host.isNewSessionDraft() &&
          hostId === this.host.getSelectedHostId() &&
          agentId === this.host.getSelectedAgentId()
        ) {
          continue;
        }
        const compKey = `${hostId}::${agentId}`;
        if (seenKeys.has(compKey)) {
          continue;
        }
        seenKeys.add(compKey);
        const cached = stageStore.getSession(hostId, agentId);
        if (
          cached !== null &&
          cached.stageRows.length > 0 &&
          (agent.latest_seq === 0 || cached.latestSeq >= agent.latest_seq)
        ) {
          continue;
        }
        let fetchRemote = false;
        if (
          remoteBudget > 0 &&
          !agent.is_running &&
          agent.latest_seq > 0 &&
          this.isHostOnlineForHydration(hostId)
        ) {
          const ttlKey = `sidebar::${compKey}`;
          if (this.tryClaimScopedSubscribe(ttlKey, SIDEBAR_PREWARM_REMOTE_TTL_MS, false)) {
            fetchRemote = true;
            remoteBudget -= 1;
          }
        }
        targets.push({
          hostId: hostId,
          agentId: agentId,
          fetchRemote: fetchRemote
        });
      }
      if (targets.length === 0) {
        return;
      }
      void this.runSequentialAgentPrewarm(targets, (): boolean => {
        if (gen !== this.sidebarPrewarmGen || this.host.isAppInBackground() || this.host.getBridge() === null) {
          return false;
        }
        const sh = this.host.getShellStore();
        return sh.breakpoint !== 'sm' || sh.sidebarOpen;
      });
    }, SIDEBAR_PREWARM_DELAY_MS);
  }

  public cancelActiveSessionSubagentPrewarm(): void {
    this.activeSubagentPrewarmGen += 1;
    if (this.activeSubagentPrewarmTimerId !== -1) {
      clearTimeout(this.activeSubagentPrewarmTimerId);
      this.activeSubagentPrewarmTimerId = -1;
    }
  }

  public scheduleActiveSessionSubagentPrewarm(hostId: string, agentId: string): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (
      this.host.getBridge() === null ||
      this.host.isAppInBackground() ||
      this.host.isNetworkOffline() ||
      cleanHost.length === 0 ||
      cleanAgent.length === 0
    ) {
      return;
    }
    const list = this.getScopedSubagentsForSession(cleanHost, cleanAgent);
    if (list.length === 0) {
      return;
    }
    let settledCount = 0;
    for (let i = 0; i < list.length; i += 1) {
      if (isSubagentSettledStatus(list[i].status)) {
        settledCount += 1;
      }
    }
    if (settledCount === 0) {
      return;
    }
    const sig = `${cleanHost}|${cleanAgent}|${list.length}|${settledCount}|${list[list.length - 1].id}|${list[list.length - 1].status}`;
    if (sig === this.lastActiveSubagentPrewarmSig) {
      return;
    }
    this.cancelActiveSessionSubagentPrewarm();
    const gen = this.activeSubagentPrewarmGen;
    this.activeSubagentPrewarmTimerId = setTimeout((): void => {
      this.activeSubagentPrewarmTimerId = -1;
      const bridge = this.host.getBridge();
      if (
        gen !== this.activeSubagentPrewarmGen ||
        bridge === null ||
        this.host.isAppInBackground() ||
        this.host.isNetworkOffline() ||
        this.host.isNewSessionDraft() ||
        this.host.getSelectedHostId() !== cleanHost ||
        this.host.getSelectedAgentId() !== cleanAgent
      ) {
        return;
      }
      const curAgent = this.host.getCurrentAgent();
      if (curAgent !== null && curAgent.agent_id === cleanAgent && curAgent.is_running) {
        return;
      }
      const latestList = this.getScopedSubagentsForSession(cleanHost, cleanAgent);
      if (latestList.length === 0) {
        return;
      }
      this.lastActiveSubagentPrewarmSig = sig;
      const stageStore = this.host.getStageStore();
      let warmedProvider = 0;
      const managedTargets: OrbitTimelinePrewarmTarget[] = [];
      for (let i = latestList.length - 1; i >= 0; i -= 1) {
        const sub = latestList[i];
        if (!isSubagentSettledStatus(sub.status)) {
          continue;
        }
        const childId = sub.child_agent_id !== null ? sub.child_agent_id.trim() : '';
        if (childId.length > 0) {
          if (managedTargets.length >= STAGE_SUBAGENT_PREWARM_MAX_MANAGED_COUNT) {
            continue;
          }
          const actualHost = resolveSubagentActualHostId(sub, cleanHost).trim();
          if (actualHost.length === 0 || !this.isHostOnlineForHydration(actualHost)) {
            continue;
          }
          const cached = stageStore.getSession(actualHost, childId);
          if (
            cached !== null &&
            cached.stageRows.length > 0 &&
            sub.last_seq > 0 &&
            cached.latestSeq >= sub.last_seq
          ) {
            continue;
          }
          const ttlKey = `stage_sub_m::${actualHost}::${childId}`;
          if (this.tryClaimScopedSubscribe(ttlKey, STAGE_SUBAGENT_PREWARM_SETTLED_TTL_MS, false)) {
            managedTargets.push({ hostId: actualHost, agentId: childId, fetchRemote: true });
          }
          continue;
        }
        if (warmedProvider >= STAGE_SUBAGENT_PREWARM_MAX_PROVIDER_COUNT) {
          continue;
        }
        const provId = (
          sub.provider_subagent_id !== undefined &&
          sub.provider_subagent_id !== null &&
          sub.provider_subagent_id.trim().length > 0
        )
          ? sub.provider_subagent_id.trim()
          : sub.id.trim();
        const parentHost = resolveSubagentDirectParentHostId(sub, cleanHost).trim();
        const parentAgent = resolveSubagentDirectParentAgentId(sub, cleanAgent).trim();
        if (
          provId.length === 0 ||
          parentHost.length === 0 ||
          parentAgent.length === 0 ||
          !this.isHostOnlineForHydration(parentHost)
        ) {
          continue;
        }
        const ttlKey = `prov::${parentHost}::${parentAgent}::${provId}`;
        if (!this.tryClaimScopedSubscribe(ttlKey, STAGE_SUBAGENT_PREWARM_SETTLED_TTL_MS, false)) {
          warmedProvider += 1;
          continue;
        }
        try {
          bridge.prewarmProviderSubagentTimeline(parentHost, parentAgent, provId, true);
          warmedProvider += 1;
        } catch (err) {
          orbitLogWarn('OrbitStore', 'scheduleActiveSessionSubagentPrewarm failed', err as Object);
        }
      }
      if (managedTargets.length > 0) {
        void this.runSequentialAgentPrewarm(managedTargets, (): boolean => {
          return (
            gen === this.activeSubagentPrewarmGen &&
            !this.host.isAppInBackground() &&
            this.host.getBridge() !== null &&
            this.host.getSelectedHostId() === cleanHost &&
            this.host.getSelectedAgentId() === cleanAgent
          );
        });
      }
    }, STAGE_SUBAGENT_PREWARM_DELAY_MS);
  }

  private async runSequentialAgentPrewarm(
    targets: readonly OrbitTimelinePrewarmTarget[],
    shouldContinue: () => boolean
  ): Promise<void> {
    for (let i = 0; i < targets.length; i += 1) {
      const bridge = this.host.getBridge();
      if (!shouldContinue() || bridge === null) {
        return;
      }
      const target = targets[i];
      try {
        await bridge.prewarmAgentTimelineAsync(
          target.hostId,
          target.agentId,
          target.fetchRemote,
          true
        );
      } catch (_err) {
        // Best-effort passive prewarm never surfaces errors to the user.
      }
    }
  }

  public prewarmCrewSubagentsForScope(rootHostId: string, rootAgentId: string): void {
    const cleanRootHost = rootHostId.trim();
    const cleanRootAgent = rootAgentId.trim();
    if (cleanRootHost.length === 0 || cleanRootAgent.length === 0) {
      return;
    }
    const list = this.getScopedSubagentsForSession(cleanRootHost, cleanRootAgent);
    if (list.length > 0) {
      this.prewarmCrewProviderSubagents(cleanRootHost, cleanRootAgent, list);
    }
  }

  public prewarmCrewProviderSubagents(
    rootHostId: string,
    rootAgentId: string,
    subagents: SessionSubagentEntryDto[]
  ): void {
    const bridge = this.host.getBridge();
    const cleanRootHost = rootHostId.trim();
    const cleanRootAgent = rootAgentId.trim();
    if (
      bridge === null ||
      this.host.isNetworkOffline() ||
      cleanRootHost.length === 0 ||
      cleanRootAgent.length === 0 ||
      subagents.length === 0
    ) {
      return;
    }
    const prioritizedProvider: SessionSubagentEntryDto[] = [];
    const prioritizedManaged: SessionSubagentEntryDto[] = [];
    for (let i = 0; i < subagents.length; i += 1) {
      const sub = subagents[i];
      if (!isSubagentSettledStatus(sub.status)) {
        if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
          prioritizedManaged.push(sub);
        } else {
          prioritizedProvider.push(sub);
        }
      }
    }
    for (let i = 0; i < subagents.length; i += 1) {
      const sub = subagents[i];
      if (isSubagentSettledStatus(sub.status)) {
        if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
          prioritizedManaged.push(sub);
        } else {
          prioritizedProvider.push(sub);
        }
      }
    }
    let warmedProvider = 0;
    for (
      let i = 0;
      i < prioritizedProvider.length && warmedProvider < CREW_PREWARM_MAX_PROVIDER_COUNT;
      i += 1
    ) {
      const sub = prioritizedProvider[i];
      const provId = (
        sub.provider_subagent_id !== undefined &&
        sub.provider_subagent_id !== null &&
        sub.provider_subagent_id.trim().length > 0
      )
        ? sub.provider_subagent_id.trim()
        : sub.id.trim();
      const parentHost = resolveSubagentDirectParentHostId(sub, cleanRootHost).trim();
      const parentAgent = resolveSubagentDirectParentAgentId(sub, cleanRootAgent).trim();
      if (
        provId.length === 0 ||
        parentHost.length === 0 ||
        parentAgent.length === 0 ||
        !this.isHostOnlineForHydration(parentHost)
      ) {
        continue;
      }
      const isSettled = isSubagentSettledStatus(sub.status);
      const key = `prov::${parentHost}::${parentAgent}::${provId}`;
      const minInterval = isSettled ? CREW_PREWARM_SETTLED_TTL_MS : SUBAGENT_TAP_DEDUPE_MS;
      if (!this.tryClaimScopedSubscribe(key, minInterval, false)) {
        warmedProvider += 1;
        continue;
      }
      try {
        bridge.prewarmProviderSubagentTimeline(parentHost, parentAgent, provId, isSettled);
        warmedProvider += 1;
      } catch (err) {
        orbitLogWarn('OrbitStore', 'prewarmCrewProviderSubagents failed', err as Object);
      }
    }

    const stageStore = this.host.getStageStore();
    const managedTargets: OrbitTimelinePrewarmTarget[] = [];
    for (
      let i = 0;
      i < prioritizedManaged.length && managedTargets.length < CREW_PREWARM_MAX_MANAGED_COUNT;
      i += 1
    ) {
      const sub = prioritizedManaged[i];
      const childId = sub.child_agent_id !== null ? sub.child_agent_id.trim() : '';
      const actualHost = resolveSubagentActualHostId(sub, cleanRootHost).trim();
      if (childId.length === 0 || actualHost.length === 0 || !this.isHostOnlineForHydration(actualHost)) {
        continue;
      }
      const cached = stageStore.getSession(actualHost, childId);
      if (
        cached !== null &&
        cached.stageRows.length > 0 &&
        sub.last_seq > 0 &&
        cached.latestSeq >= sub.last_seq
      ) {
        continue;
      }
      const isSettled = isSubagentSettledStatus(sub.status);
      const key = `crew_m::${actualHost}::${childId}`;
      const minInterval = isSettled ? CREW_PREWARM_SETTLED_TTL_MS : SUBAGENT_TAP_DEDUPE_MS;
      if (!this.tryClaimScopedSubscribe(key, minInterval, false)) {
        continue;
      }
      managedTargets.push({ hostId: actualHost, agentId: childId, fetchRemote: true });
    }
    if (managedTargets.length > 0) {
      this.crewManagedPrewarmGen += 1;
      const crewGen = this.crewManagedPrewarmGen;
      void this.runSequentialAgentPrewarm(managedTargets, (): boolean => {
        return crewGen === this.crewManagedPrewarmGen && !this.host.isAppInBackground() && this.host.getBridge() !== null;
      });
    }
  }

  public bindScopedManagedSession(
    hostId: string,
    agentId: string,
    forceSubscribe: boolean = false
  ): OrbitStageSession | null {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return null;
    }
    const stageStore = this.host.getStageStore();
    const sess = stageStore.getOrCreateSession(cleanHost, cleanAgent);
    const bridge = this.host.getBridge();
    if (bridge !== null) {
      const subKey = `managed::${cleanHost}::${cleanAgent}`;
      const shouldSubscribe = this.tryClaimScopedSubscribe(
        subKey,
        SUBAGENT_TAP_DEDUPE_MS,
        forceSubscribe
      );
      if (shouldSubscribe) {
        const expectedGen = sess.generation;
        bridge.openAgentTimelineAsync(cleanHost, cleanAgent).then((): void => {
          if (this.host.getBridge() !== null && sess.generation === expectedGen) {
            stageStore.fetchIncremental(sess, this.host.stageTailLimit()).catch((err: Object): void => {
              orbitLogWarn('OrbitStore', 'fetchIncremental failed for scoped session', err);
            });
          }
        }).catch((err: Object): void => {
          orbitLogWarn('OrbitStore', 'openAgentTimelineAsync failed for scoped session', err);
          if (this.host.getBridge() !== null && sess.generation === expectedGen) {
            stageStore.fetchIncremental(sess, this.host.stageTailLimit()).catch((fetchErr: Object): void => {
              orbitLogWarn('OrbitStore', 'fetchIncremental failed for scoped session', fetchErr);
            });
          }
        });
      } else if (sess.revision === 0) {
        stageStore.fetchIncremental(sess, this.host.stageTailLimit()).catch((err: Object): void => {
          orbitLogWarn('OrbitStore', 'fetchIncremental failed for scoped session', err);
        });
      }
    }
    return sess;
  }

  public loadScopedProviderSubagentTurnsJson(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    fallbackPrompt: string | null = null,
    subscribe: boolean = false,
    forceSubscribe: boolean = false
  ): string {
    const bridge = this.host.getBridge();
    const cleanHost = directParentHostId.trim();
    const cleanParent = directParentAgentId.trim();
    const cleanSub = providerSubagentId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanParent.length === 0 || cleanSub.length === 0) {
      return '[]';
    }
    try {
      if (subscribe) {
        const subKey = `prov::${cleanHost}::${cleanParent}::${cleanSub}`;
        if (this.tryClaimScopedSubscribe(subKey, SUBAGENT_TAP_DEDUPE_MS, forceSubscribe)) {
          bridge.openProviderSubagentTimeline(cleanHost, cleanParent, cleanSub);
        }
      }
      const cleanFallback = fallbackPrompt !== null && fallbackPrompt.trim().length > 0
        ? fallbackPrompt.trim()
        : null;
      return bridge.providerSubagentTurnsJson(cleanHost, cleanParent, cleanSub, cleanFallback);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedProviderSubagentTurnsJson failed', err as Object);
      return '[]';
    }
  }

  public loadScopedProviderSubagentTurns(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    fallbackPrompt: string | null = null,
    subscribe: boolean = false
  ): StageTurnDto[] {
    try {
      const raw = this.loadScopedProviderSubagentTurnsJson(
        directParentHostId,
        directParentAgentId,
        providerSubagentId,
        fallbackPrompt,
        subscribe
      );
      const parsed = JSON.parse(raw) as StageTurnDto[];
      return Array.isArray(parsed) ? parsed : [];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedProviderSubagentTurns failed', err as Object);
      return [];
    }
  }

  public loadScopedProviderSubagentTimeline(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    subscribe: boolean = false
  ): TimelineItemDto[] {
    const bridge = this.host.getBridge();
    const cleanHost = directParentHostId.trim();
    const cleanParent = directParentAgentId.trim();
    const cleanSub = providerSubagentId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanParent.length === 0 || cleanSub.length === 0) {
      return [];
    }
    try {
      if (subscribe) {
        bridge.openProviderSubagentTimeline(cleanHost, cleanParent, cleanSub);
      }
      const raw = bridge.providerSubagentTimelineJson(cleanHost, cleanParent, cleanSub);
      return parseProviderSubagentTimelineJson(raw);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedProviderSubagentTimeline failed', err as Object);
      return [];
    }
  }

  public steerScopedAgent(hostId: string, agentId: string, prompt: string): boolean {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    const cleanPrompt = prompt.trim();
    if (bridge === null || cleanHost.length === 0 || cleanAgent.length === 0 || cleanPrompt.length === 0) {
      return false;
    }
    try {
      bridge.sendPromptWithMeta(cleanHost, cleanAgent, cleanPrompt, cleanPrompt, null);
      this.host.showToast('Sent steer message', false);
      const stageStore = this.host.getStageStore();
      const sess = stageStore.getSession(cleanHost, cleanAgent);
      if (sess !== null) {
        stageStore.fetchIncremental(sess, 24).catch((_e: Object): void => {
          // Best-effort refresh
        });
      }
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'steerScopedAgent failed', err as Object);
      this.host.showToast((err as Error).message || 'Steer failed', true);
      return false;
    }
  }

  public archiveScopedSubagent(
    rootHostId: string,
    rootAgentId: string,
    sub: SessionSubagentEntryDto
  ): boolean {
    const cleanRootHost = rootHostId.trim();
    const cleanRootAgent = rootAgentId.trim();
    if (cleanRootHost.length === 0 || cleanRootAgent.length === 0) {
      return false;
    }
    const sidePanelStore = this.host.getSidePanelStore();
    const rootScopeKey = sidePanelStore.scopeKeyFor(cleanRootHost, cleanRootAgent);
    const actualChildHost = resolveSubagentActualHostId(sub, cleanRootHost);
    const directParentHost = resolveSubagentDirectParentHostId(sub, cleanRootHost);
    const directParentAgent = resolveSubagentDirectParentAgentId(sub, cleanRootAgent);

    if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
      const childId = sub.child_agent_id.trim();
      const bridge = this.host.getBridge();
      if (bridge === null) {
        this.host.showToast('Native core unavailable; archive request failed', true);
        return false;
      }
      try {
        bridge.archiveAgent(actualChildHost, childId);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'archiveScopedSubagent bridge call failed', err as Object);
        this.host.showToast((err as Error).message || 'Failed to queue subagent archive', true);
        return false;
      }
      sidePanelStore.removeSubagentTabs(actualChildHost, childId, undefined, false);
      const managedKey = encodeSidePanelKeyTuple(['managed_archive', actualChildHost, childId]);
      this.archivedSubagentIndex.add(managedKey);
      this.archivedManagedMarkRevByKey.set(
        managedKey,
        this.host.getFleetStore().getHostDetailRevision(actualChildHost)
      );
      this.syncArchivedSubagentKeys();
      this.host.bumpPanelDataRevision();
      this.host.reloadHostAsync(actualChildHost);
      this.host.triggerHapticPreset('success');
      return true;
    }

    const provId = (
      sub.provider_subagent_id !== undefined &&
      sub.provider_subagent_id !== null &&
      sub.provider_subagent_id.trim().length > 0
    )
      ? sub.provider_subagent_id.trim()
      : sub.id.trim();
    if (provId.length === 0) {
      return false;
    }
    sidePanelStore.removeSubagentTabs(
      directParentHost,
      provId,
      rootScopeKey,
      true,
      directParentHost,
      directParentAgent
    );
    this.archivedSubagentIndex.add(
      encodeSidePanelKeyTuple([
        'provider_archive',
        cleanRootHost,
        cleanRootAgent,
        directParentHost,
        directParentAgent,
        provId
      ])
    );
    this.syncArchivedSubagentKeys();
    this.host.bumpPanelDataRevision();
    this.host.triggerHapticPreset('success');
    return true;
  }

  private syncArchivedSubagentKeys(): void {
    const nextKeys: string[] = [];
    this.archivedSubagentIndex.forEach((k: string): void => {
      nextKeys.push(k);
    });
    this.archivedSubagentKeys = nextKeys;
  }

  public archiveSettledSubagentsForSession(
    rootHostId: string,
    rootAgentId: string,
    subagents: SessionSubagentEntryDto[]
  ): OrbitSubagentBatchArchiveOutcome {
    let queuedCount = 0;
    let dismissedCount = 0;
    let failedCount = 0;
    for (let i = 0; i < subagents.length; i += 1) {
      const sub = subagents[i];
      if (!isSubagentSettledStatus(sub.status)) {
        continue;
      }
      const isManaged = sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0;
      if (this.archiveScopedSubagent(rootHostId, rootAgentId, sub)) {
        if (isManaged) {
          queuedCount += 1;
        } else {
          dismissedCount += 1;
        }
      } else {
        failedCount += 1;
      }
    }
    const acceptedTotal = queuedCount + dismissedCount;
    if (failedCount > 0 && acceptedTotal > 0) {
      this.host.showToast(`Accepted ${acceptedTotal}, ${failedCount} failed — tap to retry`, true);
    } else if (failedCount > 0) {
      this.host.showToast(`Failed to archive ${failedCount} subagent${failedCount === 1 ? '' : 's'}`, true);
    } else if (queuedCount > 0 && dismissedCount > 0) {
      this.host.showToast(`Archive requested (${queuedCount}) · dismissed (${dismissedCount})`, false);
    } else if (queuedCount > 0) {
      this.host.showToast(`Archive requested for ${queuedCount} subagent${queuedCount === 1 ? '' : 's'}`, false);
    } else if (dismissedCount > 0) {
      this.host.showToast(`Dismissed ${dismissedCount} finished subagent${dismissedCount === 1 ? '' : 's'}`, false);
    }
    return {
      archivedCount: acceptedTotal,
      queuedCount: queuedCount,
      dismissedCount: dismissedCount,
      failedCount: failedCount
    };
  }
}
