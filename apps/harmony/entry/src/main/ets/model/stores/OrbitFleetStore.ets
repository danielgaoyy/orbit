import {
  ClientProjectDto,
  FleetOverviewDto,
  FleetSidebarDto,
  FleetSidebarRequestDto,
  HostCardDto,
  HostDetailDto,
  SidebarConversationDto,
  SidebarProjectGroupDto,
  isHostConnectionConnecting,
  isHostConnectionOnline
} from '../OrbitTypes';
import { OrbitFleetBridge } from '../OrbitCoreBridge';
import { orbitLogWarn } from '../OrbitLogger';

export const ORBIT_MAX_VISIBLE_THREADS_PER_PROJECT: number = 5;

export type OrbitSidebarRowKind =
  | 'hdr_attention'
  | 'hdr_pinned'
  | 'hdr_projects'
  | 'hdr_empty_projects'
  | 'proj'
  | 'proj_more'
  | 'conv';

export interface OrbitSidebarRow {
  readonly key: string;
  readonly kind: OrbitSidebarRowKind;
  readonly section: string;
  readonly conv: SidebarConversationDto | null;
  readonly project: SidebarProjectGroupDto | null;
  readonly showWorkspaceHint: boolean;
  readonly indentLeft: number;
  readonly hiddenCount: number;
  readonly isMoreExpanded: boolean;
  readonly isProjectCollapsed: boolean;
  readonly topGapVp?: number;
}

export interface OrbitFleetHealthSummary {
  readonly totalCount: number;
  readonly onlineCount: number;
  readonly connectingCount: number;
  readonly offlineCount: number;
  readonly showPill: boolean;
}

/**
 * Pure Desktop-parity fleet health pill summary for the mobile sidebar footer.
 * Shows the pill whenever 2+ hosts are paired, OR a single paired host is offline/connecting.
 */
export function computeOrbitFleetHealth(hosts: HostCardDto[]): OrbitFleetHealthSummary {
  let onlineCount = 0;
  let connectingCount = 0;
  let offlineCount = 0;
  for (let i = 0; i < hosts.length; i += 1) {
    const state = hosts[i].connection_state;
    if (isHostConnectionOnline(state)) {
      onlineCount += 1;
    } else if (isHostConnectionConnecting(state)) {
      connectingCount += 1;
    } else {
      offlineCount += 1;
    }
  }
  const totalCount = hosts.length;
  const showPill = totalCount > 1 || (totalCount === 1 && onlineCount === 0);
  return {
    totalCount,
    onlineCount,
    connectingCount,
    offlineCount,
    showPill
  };
}

function conversationCompositeKey(hostId: string, agentId: string): string {
  return `${hostId}::${agentId}`;
}

function filterConversationsForSidebar(
  items: SidebarConversationDto[] | undefined,
  excludedAgentKey: string,
  excludedCompositeKeys: ReadonlySet<string> | null = null
): SidebarConversationDto[] {
  if (items === undefined || items.length === 0) {
    return [];
  }
  const out: SidebarConversationDto[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const conv = items[i];
    const key = conversationCompositeKey(conv.host_id, conv.agent.agent_id);
    if (excludedAgentKey.length > 0 && key === excludedAgentKey) {
      continue;
    }
    if (excludedCompositeKeys !== null && excludedCompositeKeys.has(key)) {
      continue;
    }
    out.push(conv);
  }
  return out;
}

export function projectHiddenScopeKey(hostId: string, cwd: string): string {
  const cleanHost = hostId.trim();
  let norm = cwd.replace(/\\/g, '/').replace(/\/+$/g, '');
  if (norm.length === 0) {
    norm = '/';
  }
  return `${cleanHost}::${norm}`;
}

/**
 * Pure deterministic builder flattening `FleetSidebarDto` into virtualized `OrbitSidebarRow[]`
 * with stable `hdr:` / `conv:` / `proj:` keys across ALL paired hosts (Desktop parity).
 *
 * Rules:
 * - Preserves Core's exact cross-host ordering for Needs Attention, Pinned, and Projects.
 * - Deduplicates Pinned conversations against Needs Attention by `(host_id, agent_id)`.
 * - Filters out `is_home_workspace === true` groups that have zero visible conversations.
 * - Excludes the Personal Agent conversation from Pinned and Projects (defense-in-depth alongside core).
 * - Excludes projects explicitly hidden via Delete Project (`hiddenProjectKeys`).
 */
export function buildOrbitSidebarRows(
  sidebar: FleetSidebarDto | null,
  _selectedHostId: string,
  searchQuery: string,
  collapsedProjectIds: ReadonlySet<string>,
  expandedMoreProjectIds: ReadonlySet<string>,
  personalAgentKey: string = '',
  hiddenProjectKeys: ReadonlySet<string> | null = null
): OrbitSidebarRow[] {
  const rows: OrbitSidebarRow[] = [];
  const normalizedQuery = searchQuery.trim().toLowerCase();

  if (normalizedQuery.length === 0 && sidebar !== null) {
    // Needs Attention still surfaces a Personal Agent when it needs approval (matches core).
    const needsAttention = filterConversationsForSidebar(
      sidebar.needs_attention,
      ''
    );
    const attentionKeys: Set<string> = new Set<string>();
    if (needsAttention.length > 0) {
      rows.push({
        key: 'hdr:attention',
        kind: 'hdr_attention',
        section: 'attention',
        conv: null,
        project: null,
        showWorkspaceHint: false,
        indentLeft: 0,
        hiddenCount: 0,
        isMoreExpanded: false,
        isProjectCollapsed: false
      });
      for (let i = 0; i < needsAttention.length; i += 1) {
        const conv = needsAttention[i];
        attentionKeys.add(conversationCompositeKey(conv.host_id, conv.agent.agent_id));
        rows.push({
          key: `conv:attn:${conv.host_id}:${conv.agent.agent_id}`,
          kind: 'conv',
          section: 'attention',
          conv: conv,
          project: null,
          showWorkspaceHint: true,
          indentLeft: 4,
          hiddenCount: 0,
          isMoreExpanded: false,
          isProjectCollapsed: false
        });
      }
    }

    const pinned = filterConversationsForSidebar(
      sidebar.pinned_conversations,
      personalAgentKey,
      attentionKeys
    );
    if (pinned.length > 0) {
      rows.push({
        key: 'hdr:pinned',
        kind: 'hdr_pinned',
        section: 'pinned',
        conv: null,
        project: null,
        showWorkspaceHint: false,
        indentLeft: 0,
        hiddenCount: 0,
        isMoreExpanded: false,
        isProjectCollapsed: false
      });
      for (let i = 0; i < pinned.length; i += 1) {
        const conv = pinned[i];
        rows.push({
          key: `conv:pin:${conv.host_id}:${conv.agent.agent_id}`,
          kind: 'conv',
          section: 'pinned',
          conv: conv,
          project: null,
          showWorkspaceHint: true,
          indentLeft: 4,
          hiddenCount: 0,
          isMoreExpanded: false,
          isProjectCollapsed: false
        });
      }
    }
  }

  rows.push({
    key: 'hdr:projects',
    kind: 'hdr_projects',
    section: 'projects',
    conv: null,
    project: null,
    showWorkspaceHint: false,
    indentLeft: 0,
    hiddenCount: 0,
    isMoreExpanded: false,
    isProjectCollapsed: false
  });

  const visibleProjects: SidebarProjectGroupDto[] = [];
  const seenProjectIds: Set<string> = new Set<string>();
  const rawProjects = sidebar !== null ? sidebar.projects : [];
  for (let i = 0; i < rawProjects.length; i += 1) {
    const group = rawProjects[i];
    if (group.id.length === 0 || seenProjectIds.has(group.id)) {
      continue;
    }
    const filteredConvs = filterConversationsForSidebar(
      group.conversations,
      personalAgentKey
    );
    const hasCuratedWorkspaces = group.workspaces !== undefined && group.workspaces.length > 0;
    if (
      filteredConvs.length === 0 &&
      !hasCuratedWorkspaces &&
      group.pinned_project_id === null &&
      hiddenProjectKeys !== null &&
      hiddenProjectKeys.size > 0
    ) {
      let isHidden = hiddenProjectKeys.has(projectHiddenScopeKey(group.host_id, group.primary_cwd));
      if (!isHidden) {
        for (let d = 0; d < group.directories.length; d += 1) {
          if (hiddenProjectKeys.has(projectHiddenScopeKey(group.host_id, group.directories[d]))) {
            isHidden = true;
            break;
          }
        }
      }
      if (isHidden) {
        continue;
      }
    }
    if (group.is_home_workspace && filteredConvs.length === 0) {
      continue;
    }
    seenProjectIds.add(group.id);
    if (filteredConvs.length === group.conversations.length) {
      visibleProjects.push(group);
    } else {
      visibleProjects.push({
        id: group.id,
        host_id: group.host_id,
        name: group.name,
        primary_cwd: group.primary_cwd,
        directories: group.directories,
        git_branch: group.git_branch,
        pinned_project_id: group.pinned_project_id,
        is_home_workspace: group.is_home_workspace,
        sort_weight_ms: group.sort_weight_ms,
        scope_key: group.scope_key,
        is_collapsed: group.is_collapsed,
        conversations: filteredConvs,
        workspaces: group.workspaces,
        workspace_ids: group.workspace_ids
      });
    }
  }

  if (visibleProjects.length === 0) {
    rows.push({
      key: 'hdr:empty_projects',
      kind: 'hdr_empty_projects',
      section: 'projects',
      conv: null,
      project: null,
      showWorkspaceHint: false,
      indentLeft: 0,
      hiddenCount: 0,
      isMoreExpanded: false,
      isProjectCollapsed: false
    });
    return rows;
  }

  for (let i = 0; i < visibleProjects.length; i += 1) {
    const group = visibleProjects[i];
    const isCollapsed = normalizedQuery.length === 0 && collapsedProjectIds.has(group.id);
    const prevRow = rows.length > 0 ? rows[rows.length - 1] : null;
    const needsGroupGap = i > 0 && prevRow !== null && (prevRow.kind === 'conv' || prevRow.kind === 'proj_more');
    rows.push({
      key: `proj:${group.id}`,
      kind: 'proj',
      section: 'projects',
      conv: null,
      project: group,
      showWorkspaceHint: false,
      indentLeft: 0,
      hiddenCount: 0,
      isMoreExpanded: false,
      isProjectCollapsed: isCollapsed,
      topGapVp: needsGroupGap ? 8 : 0
    });

    if (!isCollapsed) {
      const moreExpanded = normalizedQuery.length > 0 || expandedMoreProjectIds.has(group.id);
      const total = group.conversations.length;
      const limit = moreExpanded ? total : Math.min(total, ORBIT_MAX_VISIBLE_THREADS_PER_PROJECT);
      for (let j = 0; j < limit; j += 1) {
        const conv = group.conversations[j];
        rows.push({
          key: `conv:${group.id}:${conv.host_id}:${conv.agent.agent_id}`,
          kind: 'conv',
          section: 'projects',
          conv: conv,
          project: group,
          showWorkspaceHint: false,
          indentLeft: 12,
          hiddenCount: 0,
          isMoreExpanded: false,
          isProjectCollapsed: false
        });
      }

      if (normalizedQuery.length === 0 && total > ORBIT_MAX_VISIBLE_THREADS_PER_PROJECT) {
        rows.push({
          key: `proj:more:${group.id}`,
          kind: 'proj_more',
          section: 'projects',
          conv: null,
          project: group,
          showWorkspaceHint: false,
          indentLeft: 12,
          hiddenCount: total - ORBIT_MAX_VISIBLE_THREADS_PER_PROJECT,
          isMoreExpanded: moreExpanded,
          isProjectCollapsed: false
        });
      }
    }
  }

  return rows;
}

function sidebarConversationEqual(
  a: SidebarConversationDto | null,
  b: SidebarConversationDto | null
): boolean {
  if (a === b) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  const agA = a.agent;
  const agB = b.agent;
  return (
    a.host_id === b.host_id &&
    a.is_worktree === b.is_worktree &&
    a.is_pinned === b.is_pinned &&
    a.is_unread === b.is_unread &&
    a.seen_seq === b.seen_seq &&
    agA.agent_id === agB.agent_id &&
    agA.title === agB.title &&
    agA.provider === agB.provider &&
    agA.model === agB.model &&
    agA.effort === agB.effort &&
    agA.status.state === agB.status.state &&
    agA.status_label === agB.status_label &&
    agA.is_running === agB.is_running &&
    agA.is_foreground_running === agB.is_foreground_running &&
    agA.is_background_waiting === agB.is_background_waiting &&
    agA.has_background_tasks === agB.has_background_tasks &&
    agA.has_armed_timers === agB.has_armed_timers &&
    agA.has_running_subagents === agB.has_running_subagents &&
    agA.has_pending_async_work === agB.has_pending_async_work &&
    agA.is_awaiting_permission === agB.is_awaiting_permission &&
    agA.attention === agB.attention &&
    agA.latest_seq === agB.latest_seq &&
    agA.updated_at_rfc3339 === agB.updated_at_rfc3339 &&
    agA.last_human_prompt_at_rfc3339 === agB.last_human_prompt_at_rfc3339 &&
    (agA.waiting_on?.timers ?? 0) === (agB.waiting_on?.timers ?? 0) &&
    (agA.waiting_on?.subagents ?? 0) === (agB.waiting_on?.subagents ?? 0) &&
    (agA.waiting_on?.background_tasks ?? 0) === (agB.waiting_on?.background_tasks ?? 0) &&
    (agA.waiting_on?.goals ?? 0) === (agB.waiting_on?.goals ?? 0)
  );
}

function sidebarProjectEqual(
  a: SidebarProjectGroupDto | null,
  b: SidebarProjectGroupDto | null
): boolean {
  if (a === b) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.id === b.id &&
    a.host_id === b.host_id &&
    a.name === b.name &&
    a.primary_cwd === b.primary_cwd &&
    a.git_branch === b.git_branch &&
    a.pinned_project_id === b.pinned_project_id &&
    a.is_home_workspace === b.is_home_workspace &&
    a.sort_weight_ms === b.sort_weight_ms &&
    a.is_collapsed === b.is_collapsed &&
    a.conversations.length === b.conversations.length
  );
}

function sidebarRowListsEqual(prev: OrbitSidebarRow[], next: OrbitSidebarRow[]): boolean {
  if (prev.length !== next.length) {
    return false;
  }
  for (let i = 0; i < prev.length; i += 1) {
    const a = prev[i];
    const b = next[i];
    if (
      a.key !== b.key ||
      a.kind !== b.kind ||
      a.section !== b.section ||
      a.showWorkspaceHint !== b.showWorkspaceHint ||
      a.indentLeft !== b.indentLeft ||
      a.hiddenCount !== b.hiddenCount ||
      a.isMoreExpanded !== b.isMoreExpanded ||
      a.isProjectCollapsed !== b.isProjectCollapsed ||
      a.topGapVp !== b.topGapVp ||
      !sidebarConversationEqual(a.conv, b.conv) ||
      !sidebarProjectEqual(a.project, b.project)
    ) {
      return false;
    }
  }
  return true;
}

/**
 * Multi-host Fleet & Sidebar domain store.
 * Strictly obeys the state collection rule:
 * - Rendered collections use `@Trace T[]` arrays (`hosts`, `projects`, `sidebarAttentionRows`,
 *   `sidebarPinnedRows`, `sidebarProjectListRows`).
 * - O(1) lookup indices use non-`@Trace` plain `Map` / `Set` instances synchronized whenever arrays mutate.
 */
@ObservedV2
export class OrbitFleetStore {
  @Trace public hosts: HostCardDto[] = [];
  @Trace public projects: ClientProjectDto[] = [];
  @Trace public totalPendingApprovals: number = 0;
  @Trace public fleetRevision: number = 0;
  @Trace public selectedHostId: string = '';
  @Trace public currentHostDetail: HostDetailDto | null = null;
  @Trace public sidebarView: FleetSidebarDto | null = null;
  public sidebarRows: OrbitSidebarRow[] = [];
  @Trace public sidebarAttentionRows: OrbitSidebarRow[] = [];
  @Trace public sidebarPinnedRows: OrbitSidebarRow[] = [];
  @Trace public sidebarProjectListRows: OrbitSidebarRow[] = [];
  @Trace public sidebarProjectSort: string = 'recent';
  @Trace public sidebarThreadFilter: string = 'all';
  @Trace public sidebarSearchQuery: string = '';
  @Trace public hostDetailRevision: number = 0;

  // Non-@Trace O(1) lookup indices synchronized alongside rendered arrays.
  private readonly hostById: Map<string, HostCardDto> = new Map<string, HostCardDto>();
  private readonly hostDetailById: Map<string, HostDetailDto> = new Map<string, HostDetailDto>();
  private readonly lastHostDetailRawJsonById: Map<string, string> = new Map<string, string>();
  private readonly hostGenById: Map<string, number> = new Map<string, number>();
  private readonly hostDetailRevisionByHost: Map<string, number> = new Map<string, number>();
  private readonly inFlightHostDetailGenById: Map<string, number> = new Map<string, number>();
  private readonly inFlightHostDetailPromiseById: Map<string, Promise<HostDetailDto | null>> =
    new Map<string, Promise<HostDetailDto | null>>();
  private readonly removedHostIds: Set<string> = new Set<string>();
  private readonly dirtyConversationIndex: Map<string, boolean> = new Map<string, boolean>();
  private readonly collapsedProjectIds: Set<string> = new Set<string>();
  private readonly collapsedWorkspaceIds: Set<string> = new Set<string>();
  private readonly expandedMoreProjectIds: Set<string> = new Set<string>();
  private readonly hiddenProjectKeys: Set<string> = new Set<string>();
  private personalAgentKey: string = '';
  private lastFleetOverviewRawJson: string | null = null;
  private lastFleetOverviewSnap: FleetOverviewDto | null = null;
  private lastFleetOverviewChanged: boolean = false;
  private lastSidebarRawJson: string | null = null;

  public didLastFleetOverviewChange(): boolean {
    return this.lastFleetOverviewChanged;
  }

  private bridge: OrbitFleetBridge | null = null;
  private fleetGen: number = 0;
  private hostGen: number = 0;

  public bumpHostDetailGeneration(hostId: string): number {
    if (hostId.length === 0) {
      return 0;
    }
    const next = this.bumpHostGen(hostId);
    this.inFlightHostDetailGenById.delete(hostId);
    this.inFlightHostDetailPromiseById.delete(hostId);
    if (hostId === this.selectedHostId) {
      this.hostGen += 1;
    }
    return next;
  }

  public getHostDetailGeneration(hostId: string): number {
    return this.hostGenById.get(hostId) ?? 0;
  }
  private sidebarGen: number = 0;

  private bumpHostGen(hostId: string): number {
    const next = (this.hostGenById.get(hostId) ?? 0) + 1;
    this.hostGenById.set(hostId, next);
    return next;
  }

  private bumpHostDetailRevision(hostId: string): number {
    const clean = hostId.trim();
    this.hostDetailRevision += 1;
    if (clean.length === 0) {
      return this.hostDetailRevision;
    }
    const next = (this.hostDetailRevisionByHost.get(clean) ?? 0) + 1;
    this.hostDetailRevisionByHost.set(clean, next);
    return next;
  }

  public getHostDetailRevision(hostId: string): number {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return 0;
    }
    return this.hostDetailRevisionByHost.get(clean) ?? 0;
  }

  public isHostDetailInFlight(hostId: string): boolean {
    const clean = hostId.trim();
    return clean.length > 0 && this.inFlightHostDetailGenById.has(clean);
  }

  public getAllCachedHostIds(): string[] {
    const out: string[] = [];
    this.hostDetailById.forEach((_detail: HostDetailDto, hid: string): void => {
      out.push(hid);
    });
    return out;
  }

  public setCachedHostDetailForTest(hostId: string, detail: HostDetailDto | null): void {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return;
    }
    this.bumpHostGen(clean);
    this.removedHostIds.delete(clean);
    this.inFlightHostDetailGenById.delete(clean);
    this.inFlightHostDetailPromiseById.delete(clean);
    this.lastHostDetailRawJsonById.delete(clean);
    if (detail !== null) {
      this.hostDetailById.set(clean, detail);
    } else {
      this.hostDetailById.delete(clean);
    }
    if (clean === this.selectedHostId) {
      this.currentHostDetail = detail;
    }
    this.hostDetailRevision += 1;
  }

  public ensureHostDetailAsync(hostId: string): void {
    const clean = hostId.trim();
    if (
      this.bridge === null ||
      clean.length === 0 ||
      this.hostDetailById.has(clean) ||
      this.inFlightHostDetailGenById.has(clean)
    ) {
      return;
    }
    this.reloadHostAsync(clean).catch((err: Object) => {
      orbitLogWarn('OrbitFleetStore', 'ensureHostDetailAsync failed', err);
    });
  }

  public ensureAllHostsDetailsAsync(): void {
    if (this.bridge === null) {
      return;
    }
    for (let i = 0; i < this.hosts.length; i += 1) {
      this.ensureHostDetailAsync(this.hosts[i].host_id);
    }
  }

  /**
   * Awaits an authoritative `HostDetailDto` for `hostId`, explicitly distinguishing a request
   * superseded by a newer generation for the same host (e.g. concurrent `host_changed(hostId)`)
   * from a removed host or genuine bridge failure (R3-P1-2).
   * - When `forceFresh` is `false` and a cached detail already exists, returns it immediately.
   * - When an awaited in-flight promise returns `null` solely because a newer generation bumped
   *   `hostGenById[hostId]`, re-checks the newer in-flight promise or freshly populated cache
   *   (bounded to 16 generation handoffs) instead of falsely failing navigation.
   */
  public async awaitLatestHostDetailAsync(
    hostId: string,
    forceFresh: boolean = false
  ): Promise<HostDetailDto | null> {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return null;
    }
    for (let attempt = 0; attempt < 16; attempt++) {
      if (this.removedHostIds.has(clean)) {
        return null;
      }
      if (forceFresh && attempt === 0) {
        if (this.bridge === null) {
          return null;
        }
        const expectedGen = (this.hostGenById.get(clean) ?? 0) + 1;
        const loaded = await this.reloadHostAsync(clean);
        if (loaded !== null) {
          return loaded;
        }
        if (this.removedHostIds.has(clean)) {
          return null;
        }
        if ((this.hostGenById.get(clean) ?? 0) > expectedGen) {
          continue;
        }
        return null;
      }

      if (!forceFresh && attempt === 0) {
        const initialCached = this.hostDetailById.get(clean);
        if (initialCached !== undefined) {
          return initialCached;
        }
      }

      const existingPromise = this.inFlightHostDetailPromiseById.get(clean);
      if (existingPromise !== undefined) {
        const observedGen =
          this.inFlightHostDetailGenById.get(clean) ?? (this.hostGenById.get(clean) ?? 0);
        const loaded = await existingPromise;
        if (loaded !== null) {
          return loaded;
        }
        if (this.removedHostIds.has(clean)) {
          return null;
        }
        if ((this.hostGenById.get(clean) ?? 0) > observedGen) {
          continue;
        }
        return null;
      }

      const cachedAfterSupersede = this.hostDetailById.get(clean);
      if (cachedAfterSupersede !== undefined) {
        return cachedAfterSupersede;
      }

      if (this.bridge === null) {
        return null;
      }
      const expectedGen = (this.hostGenById.get(clean) ?? 0) + 1;
      const loaded = await this.reloadHostAsync(clean);
      if (loaded !== null) {
        return loaded;
      }
      if (this.removedHostIds.has(clean)) {
        return null;
      }
      if ((this.hostGenById.get(clean) ?? 0) > expectedGen) {
        continue;
      }
      return null;
    }
    if (this.removedHostIds.has(clean)) {
      return null;
    }
    const fallbackCached = this.hostDetailById.get(clean);
    return fallbackCached !== undefined ? fallbackCached : null;
  }

  public async ensureHostDetailLoadedAsync(hostId: string): Promise<HostDetailDto | null> {
    return await this.awaitLatestHostDetailAsync(hostId, false);
  }

  public bindBridge(bridge: OrbitFleetBridge | null): void {
    this.bridge = bridge;
    this.lastFleetOverviewRawJson = null;
    this.lastFleetOverviewSnap = null;
    this.lastFleetOverviewChanged = false;
    this.lastSidebarRawJson = null;
    this.lastHostDetailRawJsonById.clear();
  }

  public setPersonalAgentKey(hostId: string, agentId: string): void {
    const next = hostId.length > 0 && agentId.length > 0 ? `${hostId}::${agentId}` : '';
    if (this.personalAgentKey === next) {
      return;
    }
    this.personalAgentKey = next;
    this.rebuildSidebarRows();
  }

  public isProjectCollapsed(projectId: string): boolean {
    return this.collapsedProjectIds.has(projectId);
  }

  public toggleProjectCollapsed(projectId: string): void {
    if (projectId.length === 0) {
      return;
    }
    if (this.collapsedProjectIds.has(projectId)) {
      this.collapsedProjectIds.delete(projectId);
    } else {
      this.collapsedProjectIds.add(projectId);
    }
    this.rebuildSidebarRows();
  }

  public isWorkspaceCollapsed(workspaceId: string): boolean {
    return this.collapsedWorkspaceIds.has(workspaceId);
  }

  public toggleWorkspaceCollapsed(workspaceId: string): boolean {
    if (workspaceId.length === 0) {
      return false;
    }
    let nextCollapsed = false;
    if (this.collapsedWorkspaceIds.has(workspaceId)) {
      this.collapsedWorkspaceIds.delete(workspaceId);
      nextCollapsed = false;
    } else {
      this.collapsedWorkspaceIds.add(workspaceId);
      nextCollapsed = true;
    }
    return nextCollapsed;
  }

  public applySyncedUiPrefsState(
    collapsedProjectIds: string[],
    collapsedWorkspaceIds: string[],
    hiddenProjectKeys: string[]
  ): boolean {
    let projChanged = false;
    const nextProjSet: Set<string> = new Set<string>();
    for (let i = 0; i < collapsedProjectIds.length; i += 1) {
      const id = collapsedProjectIds[i];
      if (id.trim().length > 0) {
        nextProjSet.add(id);
      }
    }
    if (nextProjSet.size !== this.collapsedProjectIds.size) {
      projChanged = true;
    } else {
      nextProjSet.forEach((id: string): void => {
        if (!this.collapsedProjectIds.has(id)) {
          projChanged = true;
        }
      });
    }
    if (projChanged) {
      this.collapsedProjectIds.clear();
      nextProjSet.forEach((id: string): void => {
        this.collapsedProjectIds.add(id);
      });
    }

    let wsChanged = false;
    const nextWsSet: Set<string> = new Set<string>();
    for (let i = 0; i < collapsedWorkspaceIds.length; i += 1) {
      const id = collapsedWorkspaceIds[i];
      if (id.trim().length > 0) {
        nextWsSet.add(id);
      }
    }
    if (nextWsSet.size !== this.collapsedWorkspaceIds.size) {
      wsChanged = true;
    } else {
      nextWsSet.forEach((id: string): void => {
        if (!this.collapsedWorkspaceIds.has(id)) {
          wsChanged = true;
        }
      });
    }
    if (wsChanged) {
      this.collapsedWorkspaceIds.clear();
      nextWsSet.forEach((id: string): void => {
        this.collapsedWorkspaceIds.add(id);
      });
    }

    let hiddenChanged = false;
    const nextHiddenSet: Set<string> = new Set<string>();
    for (let i = 0; i < hiddenProjectKeys.length; i += 1) {
      const key = hiddenProjectKeys[i];
      if (key.trim().length > 0) {
        nextHiddenSet.add(key);
      }
    }
    if (nextHiddenSet.size !== this.hiddenProjectKeys.size) {
      hiddenChanged = true;
    } else {
      nextHiddenSet.forEach((k: string): void => {
        if (!this.hiddenProjectKeys.has(k)) {
          hiddenChanged = true;
        }
      });
    }
    if (hiddenChanged) {
      this.hiddenProjectKeys.clear();
      nextHiddenSet.forEach((k: string): void => {
        this.hiddenProjectKeys.add(k);
      });
    }

    if (projChanged || hiddenChanged) {
      this.rebuildSidebarRows();
    }
    return projChanged || wsChanged || hiddenChanged;
  }

  public isProjectMoreExpanded(projectId: string): boolean {
    return this.expandedMoreProjectIds.has(projectId);
  }

  public toggleProjectMoreExpanded(projectId: string): void {
    if (this.expandedMoreProjectIds.has(projectId)) {
      this.expandedMoreProjectIds.delete(projectId);
    } else {
      this.expandedMoreProjectIds.add(projectId);
    }
    this.rebuildSidebarRows();
  }

  public setSidebarSearchQuery(query: string): void {
    if (this.sidebarSearchQuery === query) {
      return;
    }
    this.sidebarSearchQuery = query;
    this.rebuildSidebarRows();
  }

  public applySidebarView(next: FleetSidebarDto | null): void {
    this.lastSidebarRawJson = null;
    this.sidebarView = next;
    this.rebuildSidebarRows();
  }

  public hideProjectPaths(hostId: string, primaryCwd: string, directories: string[]): void {
    if (hostId.trim().length === 0) {
      return;
    }
    let changed = false;
    if (primaryCwd.trim().length > 0) {
      const primaryKey = projectHiddenScopeKey(hostId, primaryCwd);
      if (!this.hiddenProjectKeys.has(primaryKey)) {
        this.hiddenProjectKeys.add(primaryKey);
        changed = true;
      }
    }
    for (let i = 0; i < directories.length; i += 1) {
      if (directories[i].trim().length > 0) {
        const dirKey = projectHiddenScopeKey(hostId, directories[i]);
        if (!this.hiddenProjectKeys.has(dirKey)) {
          this.hiddenProjectKeys.add(dirKey);
          changed = true;
        }
      }
    }
    if (changed) {
      this.rebuildSidebarRows();
    }
  }

  public unhideProjectPath(hostId: string, cwd: string): void {
    if (hostId.trim().length === 0 || cwd.trim().length === 0) {
      return;
    }
    if (this.hiddenProjectKeys.delete(projectHiddenScopeKey(hostId, cwd))) {
      this.rebuildSidebarRows();
    }
  }

  public clearCollapsedProject(projectId: string): void {
    this.collapsedProjectIds.delete(projectId);
    this.expandedMoreProjectIds.delete(projectId);
  }

  public rebuildSidebarRows(): void {
    const allRows = buildOrbitSidebarRows(
      this.sidebarView,
      this.selectedHostId,
      this.sidebarSearchQuery,
      this.collapsedProjectIds,
      this.expandedMoreProjectIds,
      this.personalAgentKey,
      this.hiddenProjectKeys
    );
    this.sidebarRows = allRows;
    const attnRows: OrbitSidebarRow[] = [];
    const pinRows: OrbitSidebarRow[] = [];
    const projRows: OrbitSidebarRow[] = [];
    for (let i = 0; i < allRows.length; i += 1) {
      const row = allRows[i];
      if (row.section === 'attention' && row.kind === 'conv') {
        attnRows.push(row);
      } else if (row.section === 'pinned' && row.kind === 'conv') {
        pinRows.push(row);
      } else if (
        row.kind === 'proj' ||
        row.kind === 'proj_more' ||
        row.kind === 'hdr_empty_projects' ||
        (row.section === 'projects' && row.kind === 'conv')
      ) {
        projRows.push(row);
      }
    }
    if (!sidebarRowListsEqual(this.sidebarAttentionRows, attnRows)) {
      this.sidebarAttentionRows = attnRows;
    }
    if (!sidebarRowListsEqual(this.sidebarPinnedRows, pinRows)) {
      this.sidebarPinnedRows = pinRows;
    }
    if (!sidebarRowListsEqual(this.sidebarProjectListRows, projRows)) {
      this.sidebarProjectListRows = projRows;
    }
  }

  public getHostById(hostId: string): HostCardDto | null {
    const found = this.hostById.get(hostId);
    return found !== undefined ? found : null;
  }

  public getCachedHostDetail(hostId: string): HostDetailDto | null {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return null;
    }
    const found = this.hostDetailById.get(clean);
    return found !== undefined ? found : null;
  }

  public getAllCachedHostDetails(): Map<string, HostDetailDto> {
    return this.hostDetailById;
  }

  public isConversationDirty(hostId: string, agentId: string): boolean {
    return this.dirtyConversationIndex.get(`${hostId}::${agentId}`) === true;
  }

  public markConversationDirty(hostId: string, agentId: string): void {
    if (hostId.length === 0 || agentId.length === 0) {
      return;
    }
    const key = `${hostId}::${agentId}`;
    if (this.dirtyConversationIndex.get(key) === true) {
      return;
    }
    this.dirtyConversationIndex.set(key, true);
  }

  public clearConversationDirty(hostId: string, agentId: string): void {
    const key = `${hostId}::${agentId}`;
    this.dirtyConversationIndex.delete(key);
  }

  public applyFleetOverview(snap: FleetOverviewDto): void {
    this.lastFleetOverviewRawJson = null;
    this.lastFleetOverviewSnap = snap;
    this.hostById.clear();
    for (let i = 0; i < snap.hosts.length; i += 1) {
      this.hostById.set(snap.hosts[i].host_id, snap.hosts[i]);
      this.removedHostIds.delete(snap.hosts[i].host_id);
    }
    this.hosts = snap.hosts;
    this.projects = snap.projects;
    this.totalPendingApprovals = snap.total_pending_approvals;
    this.fleetRevision = snap.revision;
  }

  public injectSyntheticHostIfEmpty(hostId: string, displayName: string): void {
    this.removedHostIds.delete(hostId);
    if (this.hostById.has(hostId)) {
      return;
    }
    const synthetic: HostCardDto = {
      host_id: hostId,
      display_name: displayName,
      hostname: displayName,
      custom_name: null,
      ssh_alias: null,
      route_mode: 'auto',
      remote_daemon_port: 6868,
      custom_direct_endpoint: null,
      via_ssh_tunnel: false,
      last_ping_ms: 1,
      daemon_version: 'perf-replay',
      os_arch: 'ohos',
      daemon_pubkey_b64: '',
      direct_endpoints: [],
      relay_url: null,
      connection_state: 'online_direct',
      last_error: null,
      available_providers: ['antigravity'],
      workspace_count: 1,
      agent_count: 1,
      pending_approval_count: 0,
      is_local: true
    };
    this.lastFleetOverviewRawJson = null;
    this.lastFleetOverviewSnap = null;
    this.hostById.set(hostId, synthetic);
    const nextHosts: HostCardDto[] = [];
    for (let i = 0; i < this.hosts.length; i += 1) {
      nextHosts.push(this.hosts[i]);
    }
    nextHosts.push(synthetic);
    this.hosts = nextHosts;
  }

  public reloadFleetSync(): FleetOverviewDto | null {
    if (this.bridge === null) {
      this.lastFleetOverviewChanged = false;
      return null;
    }
    this.fleetGen += 1;
    try {
      const raw = this.bridge.fleetOverviewJson();
      if (this.lastFleetOverviewRawJson === raw && this.lastFleetOverviewSnap !== null) {
        this.lastFleetOverviewChanged = false;
        return this.lastFleetOverviewSnap;
      }
      const snap = JSON.parse(raw) as FleetOverviewDto;
      this.applyFleetOverview(snap);
      this.lastFleetOverviewRawJson = raw;
      this.lastFleetOverviewChanged = true;
      return snap;
    } catch (err) {
      this.lastFleetOverviewChanged = false;
      orbitLogWarn('OrbitFleetStore', 'fleetOverviewJson failed', err as Object);
      return null;
    }
  }

  public async reloadFleetAsync(): Promise<FleetOverviewDto | null> {
    if (this.bridge === null) {
      this.lastFleetOverviewChanged = false;
      return null;
    }
    this.fleetGen += 1;
    const reqGen = this.fleetGen;
    try {
      const raw = await this.bridge.fleetOverviewJsonAsync();
      if (reqGen !== this.fleetGen) {
        this.lastFleetOverviewChanged = false;
        return null;
      }
      if (this.lastFleetOverviewRawJson === raw && this.lastFleetOverviewSnap !== null) {
        this.lastFleetOverviewChanged = false;
        return this.lastFleetOverviewSnap;
      }
      const snap = JSON.parse(raw) as FleetOverviewDto;
      this.applyFleetOverview(snap);
      this.lastFleetOverviewRawJson = raw;
      this.lastFleetOverviewChanged = true;
      return snap;
    } catch (err) {
      this.lastFleetOverviewChanged = false;
      orbitLogWarn('OrbitFleetStore', 'fleetOverviewJsonAsync failed', err as Object);
      return null;
    }
  }

  public setSelectedHostId(hostId: string): boolean {
    const changed = this.selectedHostId !== hostId;
    if (changed) {
      this.hostGen += 1;
      this.selectedHostId = hostId;
      const cached = this.hostDetailById.get(hostId);
      this.currentHostDetail = cached !== undefined ? cached : null;
    }
    return changed;
  }

  public reloadHostSync(hostId: string): HostDetailDto | null {
    if (this.bridge === null || hostId.length === 0) {
      return null;
    }
    this.removedHostIds.delete(hostId);
    this.bumpHostDetailGeneration(hostId);
    try {
      const raw = this.bridge.hostDetailJson(hostId);
      const detail = JSON.parse(raw) as HostDetailDto | null;
      if (detail !== null) {
        this.hostDetailById.set(hostId, detail);
        this.lastHostDetailRawJsonById.set(hostId, raw);
      } else {
        this.hostDetailById.delete(hostId);
        this.lastHostDetailRawJsonById.delete(hostId);
      }
      if (hostId === this.selectedHostId) {
        this.currentHostDetail = detail;
      }
      this.bumpHostDetailRevision(hostId);
      return detail;
    } catch (err) {
      orbitLogWarn('OrbitFleetStore', 'hostDetailJson failed', err as Object);
      return null;
    }
  }

  public reloadHostAsync(hostId: string): Promise<HostDetailDto | null> {
    if (this.bridge === null || hostId.length === 0) {
      return Promise.resolve(null);
    }
    const bridge = this.bridge;
    this.removedHostIds.delete(hostId);
    const reqPerHostGen = this.bumpHostGen(hostId);
    const isSelected = hostId === this.selectedHostId;
    if (isSelected) {
      this.hostGen += 1;
    }
    const reqSelectedGen = this.hostGen;
    this.inFlightHostDetailGenById.set(hostId, reqPerHostGen);

    const runPromise: Promise<HostDetailDto | null> = (async (): Promise<HostDetailDto | null> => {
      try {
        const raw = await bridge.hostDetailJsonAsync(hostId);
        // Drop out-of-order or removed-host response strictly BEFORE writing cache or notifying consumers.
        if (reqPerHostGen !== this.hostGenById.get(hostId)) {
          return null;
        }
        const prevRaw = this.lastHostDetailRawJsonById.get(hostId);
        if (prevRaw !== undefined && prevRaw === raw) {
          const cached = this.hostDetailById.get(hostId);
          if (cached !== undefined) {
            if (
              isSelected &&
              hostId === this.selectedHostId &&
              reqSelectedGen === this.hostGen &&
              this.currentHostDetail !== cached
            ) {
              this.currentHostDetail = cached;
            }
            return cached;
          }
        }
        const detail = JSON.parse(raw) as HostDetailDto | null;
        if (detail !== null) {
          const prev = this.hostDetailById.get(hostId);
          if (prev !== undefined && prev.revision > detail.revision) {
            return null;
          }
          this.hostDetailById.set(hostId, detail);
          this.lastHostDetailRawJsonById.set(hostId, raw);
        } else {
          this.hostDetailById.delete(hostId);
          this.lastHostDetailRawJsonById.delete(hostId);
        }
        if (isSelected && hostId === this.selectedHostId && reqSelectedGen === this.hostGen) {
          this.currentHostDetail = detail;
        }
        this.bumpHostDetailRevision(hostId);
        return detail;
      } catch (err) {
        orbitLogWarn('OrbitFleetStore', 'hostDetailJsonAsync failed', err as Object);
        return null;
      } finally {
        if (this.inFlightHostDetailGenById.get(hostId) === reqPerHostGen) {
          this.inFlightHostDetailGenById.delete(hostId);
          this.inFlightHostDetailPromiseById.delete(hostId);
        }
      }
    })();

    this.inFlightHostDetailPromiseById.set(hostId, runPromise);
    return runPromise;
  }

  public buildSidebarRequest(
    activeAgentId: string | null,
    activeCwd: string | null
  ): FleetSidebarRequestDto {
    const resolvedSort = (this.sidebarProjectSort === 'name' || this.sidebarProjectSort === 'alphabetical')
      ? 'alphabetical'
      : (this.sidebarProjectSort === 'manual' ? 'manual' : 'recent');
    return {
      sort: resolvedSort,
      filter: this.sidebarThreadFilter === 'active_unread' ? 'active_unread' : 'all',
      query: this.sidebarSearchQuery,
      active_host_id: this.selectedHostId.length > 0 ? this.selectedHostId : null,
      active_agent_id: (activeAgentId !== null && activeAgentId.length > 0) ? activeAgentId : null,
      active_cwd: (activeCwd !== null && activeCwd.length > 0) ? activeCwd : null
    };
  }

  public refreshSidebarSync(
    activeAgentId: string | null,
    activeCwd: string | null
  ): FleetSidebarDto | null {
    if (this.bridge === null) {
      return null;
    }
    this.sidebarGen += 1;
    try {
      const req = this.buildSidebarRequest(activeAgentId, activeCwd);
      const raw = this.bridge.fleetSidebarByRequestJson(JSON.stringify(req));
      if (this.lastSidebarRawJson === raw && this.sidebarView !== null) {
        return this.sidebarView;
      }
      const parsed = JSON.parse(raw) as FleetSidebarDto;
      this.applySidebarView(parsed);
      this.lastSidebarRawJson = raw;
      return parsed;
    } catch (err) {
      orbitLogWarn('OrbitFleetStore', 'fleetSidebarByRequestJson failed', err as Object);
      return null;
    }
  }

  public async refreshSidebarAsync(
    activeAgentId: string | null,
    activeCwd: string | null
  ): Promise<FleetSidebarDto | null> {
    if (this.bridge === null) {
      return null;
    }
    this.sidebarGen += 1;
    const reqGen = this.sidebarGen;
    try {
      const req = this.buildSidebarRequest(activeAgentId, activeCwd);
      const raw = await this.bridge.fleetSidebarByRequestJsonAsync(JSON.stringify(req));
      if (reqGen !== this.sidebarGen) {
        return null;
      }
      if (this.lastSidebarRawJson === raw && this.sidebarView !== null) {
        return this.sidebarView;
      }
      const parsed = JSON.parse(raw) as FleetSidebarDto;
      this.applySidebarView(parsed);
      this.lastSidebarRawJson = raw;
      return parsed;
    } catch (err) {
      orbitLogWarn('OrbitFleetStore', 'fleetSidebarByRequestJsonAsync failed', err as Object);
      return null;
    }
  }

  public otherHostsPendingApprovals(): number {
    let total = 0;
    for (let i = 0; i < this.hosts.length; i += 1) {
      if (this.hosts[i].host_id !== this.selectedHostId) {
        total += this.hosts[i].pending_approval_count;
      }
    }
    return total;
  }

  /**
   * Drops cached `HostDetailDto` snapshots and raw JSON baselines for non-active hosts under
   * critical memory pressure without marking those hosts removed (they re-hydrate lazily on switch).
   */
  public trimBackgroundHosts(keepHostId: string): number {
    const cleanKeep = keepHostId.trim();
    const toDrop: string[] = [];
    this.hostDetailById.forEach((_detail: HostDetailDto, hostId: string): void => {
      if (hostId !== cleanKeep) {
        toDrop.push(hostId);
      }
    });
    for (let i = 0; i < toDrop.length; i += 1) {
      const id = toDrop[i];
      this.hostDetailById.delete(id);
      this.lastHostDetailRawJsonById.delete(id);
    }
    return toDrop.length;
  }

  public removeCachedHost(hostId: string): void {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return;
    }
    // Bump per-host generation and mark removed so any in-flight `reloadHostAsync` or
    // `awaitLatestHostDetailAsync` terminates immediately without writing cache (P1-12 + R3-P1-2).
    this.removedHostIds.add(clean);
    this.bumpHostGen(clean);
    this.inFlightHostDetailGenById.delete(clean);
    this.inFlightHostDetailPromiseById.delete(clean);
    this.hostDetailById.delete(clean);
    this.lastHostDetailRawJsonById.delete(clean);
    this.hostById.delete(clean);
    this.lastFleetOverviewRawJson = null;
    this.lastFleetOverviewSnap = null;
    this.lastFleetOverviewChanged = false;
    if (this.dirtyConversationIndex.size > 0) {
      const dirtyPrefix = `${clean}::`;
      const staleDirtyKeys: string[] = [];
      this.dirtyConversationIndex.forEach((_flag: boolean, key: string): void => {
        if (key.startsWith(dirtyPrefix)) {
          staleDirtyKeys.push(key);
        }
      });
      for (let i = 0; i < staleDirtyKeys.length; i += 1) {
        this.dirtyConversationIndex.delete(staleDirtyKeys[i]);
      }
    }
    if (this.selectedHostId === clean) {
      this.hostGen += 1;
      this.currentHostDetail = null;
    }
    this.bumpHostDetailRevision(clean);
  }
}
