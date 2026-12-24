import {
  AgentCardDto,
  ProviderModelCatalogDto,
  SessionSubagentEntryDto,
  formatEffortLabel,
  formatProviderLabel
} from './OrbitTypes';
import {
  isAgentBackgroundWaiting,
  isAgentForegroundRunning
} from '../components/composer/ComposerDispatchLogic';

export type OrbitAgentListItemVariant = 'row' | 'card';

const TIMER_WAIT_RE: RegExp = /^waiting\b.*\btimers?\b/i;
const CLAUDE_PREFIX_RE: RegExp = /^Claude\s+/i;

export interface OrbitSidebarRowDisplayState {
  readonly rowStatus: string;
  readonly isUnread: boolean;
  readonly hasArmedTimers: boolean;
}

export function isAgentListItemActiveStatus(status: string): boolean {
  return status === 'running' || status === 'awaiting_permission';
}

export function resolveAgentListStatusResource(status: string): Resource {
  if (status === 'awaiting_permission') {
    return $r('app.string.overview_subagentApprovalRequired');
  }
  if (status === 'running') {
    return $r('app.string.overview_subagentWorking');
  }
  if (status === 'failed') {
    return $r('app.string.overview_subagentFailed');
  }
  if (status === 'canceled') {
    return $r('app.string.overview_subagentStopped');
  }
  if (status === 'completed') {
    return $r('app.string.overview_subagentFinished');
  }
  return $r('app.string.overview_subagentIdle');
}

function isLowerLabelCanceled(lower: string): boolean {
  return (
    lower.includes('cancel') ||
    lower.includes('interrupt') ||
    lower.includes('stopped') ||
    lower.includes('closed')
  );
}

function isLowerLabelFailed(lower: string): boolean {
  return lower.includes('error') || lower.includes('fail');
}

function isAgentStatusCanceled(agent: AgentCardDto | null | undefined): boolean {
  if (agent === null || agent === undefined) {
    return false;
  }
  const state = agent.status?.state ?? '';
  if (state === 'closed') {
    return true;
  }
  const lower = (agent.status_label ?? '').toLowerCase();
  return lower.length > 0 && isLowerLabelCanceled(lower);
}

function isTimerOnlyWaitingNonRunning(agent: AgentCardDto): boolean {
  if (typeof agent.has_armed_timers === 'boolean') {
    return agent.has_armed_timers;
  }
  const lbl = (agent.status_label ?? '').trim();
  return lbl.length > 0 && TIMER_WAIT_RE.test(lbl);
}

function isAsyncWorkRunningNonRunning(agent: AgentCardDto, timerWaiting: boolean): boolean {
  const w = agent.waiting_on;
  if (w !== undefined && w !== null) {
    if (w.subagents > 0 || w.background_tasks > 0 || w.goals > 0) {
      return true;
    }
    if (w.timers > 0) {
      return false;
    }
  }
  if (agent.has_running_subagents === true || isAgentBackgroundWaiting(agent.has_background_tasks, agent.status_label)) {
    return true;
  }
  if (timerWaiting) {
    return false;
  }
  return agent.has_pending_async_work === true;
}

function isSessionInFlightNonRunning(agent: AgentCardDto): boolean {
  return (
    agent.has_running_subagents === true ||
    agent.has_pending_async_work === true ||
    isTimerOnlyWaitingNonRunning(agent) ||
    isAgentBackgroundWaiting(agent.has_background_tasks, agent.status_label)
  );
}

export function isAgentTimerOnlyWaiting(agent: AgentCardDto | null | undefined): boolean {
  if (agent === null || agent === undefined) {
    return false;
  }
  if (mapAgentCardToListStatus(agent) === 'running') {
    return false;
  }
  return isTimerOnlyWaitingNonRunning(agent);
}

export function isAgentAsyncWorkRunning(agent: AgentCardDto | null | undefined): boolean {
  if (agent === null || agent === undefined) {
    return false;
  }
  if (agent.has_running_subagents === true) {
    return true;
  }
  const timerWaiting = isAgentTimerOnlyWaiting(agent);
  return isAsyncWorkRunningNonRunning(agent, timerWaiting);
}

export function isAgentSessionInFlight(agent: AgentCardDto | null | undefined): boolean {
  if (agent === null || agent === undefined) {
    return false;
  }
  if (
    agent.has_running_subagents === true ||
    agent.has_pending_async_work === true ||
    mapAgentCardToListStatus(agent) === 'running'
  ) {
    return true;
  }
  return (
    isTimerOnlyWaitingNonRunning(agent) ||
    isAgentBackgroundWaiting(agent.has_background_tasks, agent.status_label)
  );
}

export function isSidebarConversationEffectiveUnread(
  agent: AgentCardDto,
  convUnread: boolean,
  isSelected: boolean
): boolean {
  if (isSelected || agent.is_awaiting_permission) {
    return false;
  }
  if (mapAgentCardToListStatus(agent) === 'running') {
    return false;
  }
  if (agent.attention === 'manual_unread' || agent.attention === 'error') {
    return true;
  }
  if (!convUnread) {
    return false;
  }
  return !isSessionInFlightNonRunning(agent);
}

export function mapAgentCardToSidebarRowStatus(agent: AgentCardDto): string {
  const base = mapAgentCardToListStatus(agent);
  if (base === 'awaiting_permission' || base === 'failed' || base === 'running') {
    return base;
  }
  if (isAsyncWorkRunningNonRunning(agent, isTimerOnlyWaitingNonRunning(agent))) {
    return 'running';
  }
  return base;
}

export function resolveSidebarRowDisplayState(
  agent: AgentCardDto,
  convUnread: boolean,
  isSelected: boolean
): OrbitSidebarRowDisplayState {
  const base = mapAgentCardToListStatus(agent);
  if (base === 'running') {
    return {
      rowStatus: 'running',
      isUnread: false,
      hasArmedTimers: false
    };
  }
  const timerOnlyWaiting = isTimerOnlyWaitingNonRunning(agent);
  const asyncRunning = isAsyncWorkRunningNonRunning(agent, timerOnlyWaiting);
  const bgWaiting = isAgentBackgroundWaiting(agent.has_background_tasks, agent.status_label);
  const rowStatus =
    base === 'awaiting_permission' || base === 'failed'
      ? base
      : (asyncRunning ? 'running' : base);
  let isUnread = false;
  if (!isSelected && !agent.is_awaiting_permission) {
    if (agent.attention === 'manual_unread' || agent.attention === 'error') {
      isUnread = true;
    } else if (convUnread) {
      const inFlight =
        agent.has_running_subagents === true ||
        agent.has_pending_async_work === true ||
        timerOnlyWaiting ||
        bgWaiting;
      isUnread = !inFlight;
    }
  }
  return {
    rowStatus: rowStatus,
    isUnread: isUnread,
    hasArmedTimers: timerOnlyWaiting
  };
}

export function isAgentTimerOrBackgroundWaiting(agent: AgentCardDto | null | undefined): boolean {
  if (agent === null || agent === undefined) {
    return false;
  }
  const state = agent.status?.state ?? '';
  const isWakeupWaiting =
    state === 'autonomous_wakeup' &&
    typeof agent.status?.source === 'string' &&
    agent.status.source.trim().startsWith('waiting:');
  return (
    agent.has_armed_timers === true ||
    agent.is_background_waiting === true ||
    isWakeupWaiting ||
    isAgentBackgroundWaiting(agent.has_background_tasks, agent.status_label)
  );
}

export function mapAgentCardToListStatus(agent: AgentCardDto): string {
  const state = (agent.status?.state ?? '').trim().toLowerCase();
  if (agent.is_awaiting_permission || state === 'awaiting_permission') {
    return 'awaiting_permission';
  }
  if (state === 'error' || state === 'crashed' || state === 'failed') {
    return 'failed';
  }
  if (state === 'closed') {
    return 'canceled';
  }
  const isWakeupWaiting =
    state === 'autonomous_wakeup' &&
    typeof agent.status?.source === 'string' &&
    agent.status.source.trim().startsWith('waiting:');
  const isBgWaiting =
    agent.is_background_waiting === true ||
    isAgentBackgroundWaiting(agent.has_background_tasks, agent.status_label);
  const fgRunning =
    !isWakeupWaiting &&
    (typeof agent.is_foreground_running === 'boolean'
      ? agent.is_foreground_running
      : !isBgWaiting &&
        (state === 'initializing' ||
          state === 'running' ||
          state === 'autonomous_wakeup' ||
          isAgentForegroundRunning(agent.is_running, false, agent.status_label)));
  if (fgRunning) {
    return 'running';
  }
  if (agent.has_armed_timers === true || isBgWaiting || isWakeupWaiting) {
    return 'idle';
  }
  const lowerLabel = (agent.status_label ?? '').toLowerCase();
  if (lowerLabel.length > 0) {
    if (isLowerLabelFailed(lowerLabel)) {
      return 'failed';
    }
    if (isLowerLabelCanceled(lowerLabel)) {
      return 'canceled';
    }
  }
  return 'idle';
}

export function mapBriefingStateToListStatus(
  state: string,
  liveAgent?: AgentCardDto | null
): string {
  if (state === 'awaiting') {
    return 'awaiting_permission';
  }
  if (state === 'running') {
    return 'running';
  }
  if (state === 'error') {
    return 'failed';
  }
  if (state === 'done') {
    return isAgentStatusCanceled(liveAgent) ? 'canceled' : 'completed';
  }
  return 'idle';
}

export interface StrippedAgyModel {
  readonly baseId: string;
  readonly inferredEffort: string;
}

const AGY_EFFORT_SUFFIX_RE: RegExp = /^(.*)-(xhigh|ultra|medium|high|low|max)$/i;
const DATE_COMPACT_SUFFIX_RE: RegExp = /-\d{8}$/;
const DATE_ISO_SUFFIX_RE: RegExp = /-\d{4}-\d{2}-\d{2}$/;
const PREVIEW_SUFFIX_RE: RegExp = /-(?:latest|preview(?:-[a-z0-9-]+)?|exp(?:-[a-z0-9-]+)?)$/i;
const CLAUDE_SLUG_PREFIX_RE: RegExp = /^claude-/i;
const GPT_SLUG_RE: RegExp = /^gpt-(\d+(?:[.-]\d+)?)(?:-(.+))?$/i;
const O_SERIES_SLUG_RE: RegExp = /^(o\d+)(?:-(.+))?$/i;
const VER_DASH_RE: RegExp = /(\d+)-(\d+)(?=-|$)/g;
const DIGIT_START_RE: RegExp = /^\d/;

export function stripAgyEffortSuffix(modelId: string): StrippedAgyModel {
  const trimmed = modelId.trim();
  const m = AGY_EFFORT_SUFFIX_RE.exec(trimmed);
  if (m === null || trimmed.toLowerCase() === 'gpt-oss-120b-medium') {
    return { baseId: trimmed, inferredEffort: '' };
  }
  return {
    baseId: m[1],
    inferredEffort: m[2].toLowerCase()
  };
}

function capitalizeSlugWords(raw: string, preserveLeadingDigit: boolean): string {
  const parts = raw.split('-');
  const out: string[] = [];
  for (let i = 0; i < parts.length; i += 1) {
    const w = parts[i];
    if (w.length === 0) {
      continue;
    }
    if (preserveLeadingDigit && DIGIT_START_RE.test(w)) {
      out.push(w);
    } else {
      out.push(w.charAt(0).toUpperCase() + w.substring(1));
    }
  }
  return out.join(' ');
}

export function unwrapModelSlugTuple(rawId: string): string {
  const trimmed = rawId.trim();
  if (trimmed.startsWith('[')) {
    try {
      const parsed: Object = JSON.parse(trimmed) as Object;
      if (Array.isArray(parsed)) {
        const tuple = parsed as Object[];
        if (tuple.length === 2 && typeof tuple[1] === 'string') {
          const model = (tuple[1] as string).trim();
          if (model.length > 0) {
            return model;
          }
        }
      }
    } catch {
      // Keep raw string if not a JSON tuple
    }
  }
  return trimmed;
}

export function prettifyModelSlug(rawId: string, providerRaw?: string | null): string {
  let cleaned = unwrapModelSlugTuple(rawId)
    .replace(DATE_COMPACT_SUFFIX_RE, '')
    .replace(DATE_ISO_SUFFIX_RE, '')
    .replace(PREVIEW_SUFFIX_RE, '');

  const provider = (providerRaw ?? '').trim().toLowerCase();
  if (provider === 'antigravity' || provider === 'agy') {
    cleaned = stripAgyEffortSuffix(cleaned).baseId;
  } else if (provider === 'claude_code' || provider === 'claude') {
    cleaned = cleaned.replace(CLAUDE_SLUG_PREFIX_RE, '');
  }

  const gptMatch = GPT_SLUG_RE.exec(cleaned);
  if (gptMatch !== null) {
    const ver = gptMatch[1].replace('-', '.');
    if (gptMatch[2] === undefined || gptMatch[2].length === 0) {
      return `GPT ${ver}`;
    }
    return `GPT ${ver} ${capitalizeSlugWords(gptMatch[2], false)}`;
  }

  const oMatch = O_SERIES_SLUG_RE.exec(cleaned);
  if (oMatch !== null) {
    const base = oMatch[1].toLowerCase();
    if (oMatch[2] === undefined || oMatch[2].length === 0) {
      return base;
    }
    return `${base} ${capitalizeSlugWords(oMatch[2], false)}`;
  }

  cleaned = cleaned.replace(VER_DASH_RE, '$1.$2');
  return capitalizeSlugWords(cleaned, true);
}

function formatCompactModelString(provider: string, formatted: string): string {
  const compact = provider === 'claude_code'
    ? formatted.replace(CLAUDE_PREFIX_RE, '').trim()
    : formatted.trim();
  return compact.length > 0 && compact.toLowerCase() !== 'default' ? compact : '';
}

export function buildProviderModelLabelIndex(
  catalogs: ProviderModelCatalogDto[]
): Map<string, Map<string, string>> {
  const index = new Map<string, Map<string, string>>();
  for (let i = 0; i < catalogs.length; i += 1) {
    const cat = catalogs[i];
    const providerKey = cat.provider.trim().toLowerCase();
    let modelMap = index.get(providerKey);
    if (modelMap === undefined) {
      modelMap = new Map<string, string>();
      index.set(providerKey, modelMap);
    }
    for (let j = 0; j < cat.models.length; j += 1) {
      const spec = cat.models[j];
      const lowerId = spec.id.trim().toLowerCase();
      if (lowerId.length > 0 && !modelMap.has(lowerId)) {
        modelMap.set(lowerId, spec.label);
      }
    }
  }
  return index;
}

export function resolveCompactModelLabelFromIndex(
  providerRaw: string | null | undefined,
  modelRaw: string | null | undefined,
  index: Map<string, Map<string, string>>
): string {
  const rawModel = (modelRaw ?? '').trim();
  if (rawModel.length === 0 || rawModel.toLowerCase() === 'default') {
    return '';
  }
  const provider = (providerRaw ?? '').trim().toLowerCase();
  if (provider === 'acp') {
    return rawModel;
  }
  const modelMap = index.get(provider);
  const lowered = rawModel.toLowerCase();
  let formatted: string | undefined = modelMap !== undefined ? modelMap.get(lowered) : undefined;
  if (formatted === undefined && modelMap !== undefined && (provider === 'antigravity' || provider === 'agy')) {
    const stripped = stripAgyEffortSuffix(rawModel).baseId.toLowerCase();
    formatted = modelMap.get(stripped);
  }
  if (formatted === undefined && modelMap !== undefined && provider === 'claude_code') {
    const needle = `-${lowered}-`;
    modelMap.forEach((label: string, idKey: string): void => {
      if (formatted === undefined && idKey.indexOf(needle) >= 0) {
        formatted = label;
      }
    });
  }
  const resolved = formatted !== undefined ? formatted : prettifyModelSlug(rawModel, provider);
  return formatCompactModelString(provider, resolved);
}

export function resolveCompactAgentModelLabelFromIndex(
  agent: AgentCardDto | null | undefined,
  index: Map<string, Map<string, string>>
): string {
  if (agent === null || agent === undefined) {
    return '';
  }
  return resolveCompactModelLabelFromIndex(agent.provider, agent.model, index);
}

export function resolveCompactAgentModelLabel(
  agent: AgentCardDto | null | undefined,
  catalogs: ProviderModelCatalogDto[]
): string {
  if (agent === null || agent === undefined) {
    return '';
  }
  return resolveCompactModelLabelFromIndex(
    agent.provider,
    agent.model,
    buildProviderModelLabelIndex(catalogs)
  );
}

export function resolveAgentFallbackLabel(agent: AgentCardDto | null | undefined): string {
  if (agent === null || agent === undefined) {
    return '';
  }
  const provider = agent.provider.trim().toLowerCase();
  if (provider === 'acp') {
    const directAcp = (agent.acp_agent_id ?? '').trim();
    if (directAcp.length > 0) {
      return directAcp;
    }
    if (agent.labels !== undefined && agent.labels !== null) {
      const labelAcp = (agent.labels['orbit.acp_agent_id'] ?? agent.labels['acp_agent_id'] ?? '').trim();
      if (labelAcp.length > 0) {
        return labelAcp;
      }
    }
    return formatProviderLabel('acp');
  }
  if (agent.provider.trim().length > 0) {
    return formatProviderLabel(agent.provider);
  }
  return '';
}

export function resolveAgentEffortDisplay(agent: AgentCardDto | null | undefined): string {
  if (agent === null || agent === undefined) {
    return '';
  }
  const explicit = formatEffortLabel(agent.effort);
  if (explicit.length > 0) {
    return explicit;
  }
  const prov = agent.provider.trim().toLowerCase();
  if ((prov === 'antigravity' || prov === 'agy') && agent.model !== null && agent.model.trim().length > 0) {
    return formatEffortLabel(stripAgyEffortSuffix(agent.model).inferredEffort);
  }
  return '';
}

export function resolveSubagentEffortDisplay(
  liveCard: AgentCardDto | null | undefined,
  providerRaw: string | null | undefined,
  modelRaw: string | null | undefined
): string {
  const fromCard = resolveAgentEffortDisplay(liveCard);
  if (fromCard.length > 0) {
    return fromCard;
  }
  const prov = (providerRaw ?? '').trim().toLowerCase();
  const rawModel = (modelRaw ?? '').trim();
  if ((prov === 'antigravity' || prov === 'agy') && rawModel.length > 0) {
    return formatEffortLabel(stripAgyEffortSuffix(rawModel).inferredEffort);
  }
  return '';
}

/**
 * Resolves the target host ID for a Stage Crew subagent entry by consuming `sub.host_id`
 * projected by `crates/orbit-client-core/src/stage.rs:406` before falling back to the active host.
 */
export function resolveCrewSubagentHostId(
  sub: SessionSubagentEntryDto,
  fallbackHostId: string
): string {
  const projected = (sub.host_id ?? '').trim();
  return projected.length > 0 ? projected : fallbackHostId.trim();
}

/**
 * Resolves the authoritative tree depth for a Stage Crew subagent entry:
 * consumes core-projected `sub.depth` first (supporting remote subagents at `depth >= 4`),
 * and falls back to walking `parent_agent_id` / `parent_host_id` links across cached hosts.
 */
export function resolveCrewSubagentDepth(
  sub: SessionSubagentEntryDto,
  rootAgentId: string,
  fallbackHostId: string,
  findAgentOnHost: (hostId: string, agentId: string) => AgentCardDto | null
): number {
  if (typeof sub.depth === 'number' && Number.isFinite(sub.depth) && sub.depth > 0) {
    return Math.floor(sub.depth);
  }
  const childId = (sub.child_agent_id ?? '').trim();
  if (childId.length === 0) {
    return 1;
  }
  const startHost = resolveCrewSubagentHostId(sub, fallbackHostId);
  let curr = findAgentOnHost(startHost, childId);
  if (curr === null) {
    return 1;
  }
  const firstParentId = (curr.parent_agent_id ?? '').trim();
  if (firstParentId.length === 0 || firstParentId === rootAgentId) {
    return 1;
  }
  const firstParentHost = (curr.parent_host_id ?? '').trim();
  const firstNextHost = firstParentHost.length > 0 ? firstParentHost : startHost;
  if (firstNextHost === startHost && firstParentId === childId) {
    return 1;
  }
  let next = findAgentOnHost(firstNextHost, firstParentId);
  if (next === null) {
    return 1;
  }
  let currHost = firstNextHost;
  let depth = 2;
  curr = next;
  let visited: Set<string> | null = null;
  while (depth < 6) {
    const parentId = (curr.parent_agent_id ?? '').trim();
    if (parentId.length === 0 || parentId === rootAgentId) {
      break;
    }
    const trimmedParentHost = (curr.parent_host_id ?? '').trim();
    const nextHost = trimmedParentHost.length > 0 ? trimmedParentHost : currHost;
    if (visited === null) {
      visited = new Set<string>([`${startHost}::${childId}`, `${firstNextHost}::${firstParentId}`]);
    }
    const visitKey = `${nextHost}::${parentId}`;
    if (visited.has(visitKey)) {
      break;
    }
    visited.add(visitKey);
    next = findAgentOnHost(nextHost, parentId);
    if (next === null) {
      break;
    }
    depth += 1;
    curr = next;
    currHost = nextHost;
  }
  return depth;
}

/**
 * Maps a Stage Crew `SessionSubagentEntryDto` (and optional cached live `AgentCardDto`) to a
 * canonical list status. Matches Desktop `apps/desktop/src/lib/subagents.ts:229`:
 * - Explicit wire `'denied'` ALWAYS maps to `'failed'` and NEVER compares parent tool `last_seq`
 *   against the child session's independent `latest_seq` stream (preventing stale cached child
 *   `running` or `idle` cards from masking a denied dispatch).
 * - `'failed'` and `'denied'` map to `'failed'` (never `'completed'`).
 */
export function mapCrewSubagentStatus(
  sub: SessionSubagentEntryDto,
  live: AgentCardDto | null
): string {
  const wireLower = (sub.status ?? '').trim().toLowerCase();
  if (wireLower === 'denied') {
    return 'failed';
  }
  if (live !== null) {
    const base = mapAgentCardToListStatus(live);
    if (
      base === 'awaiting_permission' ||
      base === 'failed' ||
      base === 'canceled' ||
      base === 'running'
    ) {
      return base;
    }
    if (isSessionInFlightNonRunning(live)) {
      return 'running';
    }
    if (
      live.latest_seq > 0 ||
      wireLower === 'completed' ||
      wireLower === 'done' ||
      wireLower === 'succeeded'
    ) {
      return 'completed';
    }
    return 'idle';
  }
  if (wireLower === 'running' || wireLower === 'in_progress') {
    return 'running';
  }
  if (wireLower === 'awaiting_permission') {
    return 'awaiting_permission';
  }
  if (wireLower === 'failed' || wireLower === 'error') {
    return 'failed';
  }
  if (wireLower === 'canceled' || wireLower === 'cancelled' || wireLower === 'stopped') {
    return 'canceled';
  }
  return 'completed';
}

export function isAgentCardArchived(agent: AgentCardDto | null | undefined): boolean {
  if (agent === null || agent === undefined) {
    return false;
  }
  return (
    agent.archived_at_rfc3339 !== undefined &&
    agent.archived_at_rfc3339 !== null &&
    agent.archived_at_rfc3339.trim().length > 0
  );
}

export function mapProviderSubagentStatus(rawStatus: string): string {
  const s = rawStatus.trim().toLowerCase();
  if (
    s === 'running' ||
    s === 'working' ||
    s === 'streaming' ||
    s === 'initializing' ||
    s === 'in_progress'
  ) {
    return 'running';
  }
  if (s === 'awaiting_permission') {
    return 'awaiting_permission';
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

export function mapManagedSubagentCardStatus(
  live: AgentCardDto,
  treatAsSubagent: boolean = false
): string {
  const base = mapAgentCardToListStatus(live);
  let raw = base;
  if (
    base !== 'awaiting_permission' &&
    base !== 'failed' &&
    base !== 'canceled' &&
    base !== 'running'
  ) {
    if (isSessionInFlightNonRunning(live)) {
      raw = 'running';
    } else {
      const hasParent =
        live.parent_agent_id !== undefined &&
        live.parent_agent_id !== null &&
        live.parent_agent_id.trim().length > 0;
      if ((hasParent || treatAsSubagent) && live.latest_seq > 0) {
        raw = 'completed';
      }
    }
  }
  if (isAgentCardArchived(live) && (raw === 'running' || raw === 'awaiting_permission')) {
    return 'completed';
  }
  return raw;
}

export function resolveCrewSubagentRowStatus(
  sub: SessionSubagentEntryDto,
  live: AgentCardDto | null
): string {
  if (live === null) {
    const wire = (sub.status ?? '').trim().toLowerCase();
    if (wire === 'working' || wire === 'streaming' || wire === 'initializing') {
      return 'running';
    }
    if (wire === 'idle') {
      return 'idle';
    }
  }
  const status = mapCrewSubagentStatus(sub, live);
  if (isAgentCardArchived(live) && (status === 'running' || status === 'awaiting_permission')) {
    return 'completed';
  }
  return status;
}
