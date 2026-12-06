import { basenameOfPath } from '../../model/OrbitTypes';

export type TopBarHeaderMode =
  | 'unpaired'
  | 'pa_setup'
  | 'draft'
  | 'subagent'
  | 'personal_agent'
  | 'active_session';

export type TopBarDegradedTone = 'none' | 'warning' | 'connecting' | 'danger';

export type TopBarTitleAction = 'none' | 'pair_host' | 'reconnect' | 'workspace_menu';

export interface TopBarDisplayInput {
  readonly hasPairedHosts: boolean;
  readonly isShowingPaSetup: boolean;
  readonly isPersonalAgentSession: boolean;
  readonly isDraft: boolean;
  readonly currentAgentTitle: string;
  readonly activeCwd: string;
  readonly hostName: string;
  readonly hostCount: number;
  readonly isConnectionHealthy: boolean;
  readonly isNetworkOffline?: boolean;
  readonly connectionState: string;
  readonly viaSshTunnel: boolean;
  readonly gitBranch: string;
  readonly isWorktree?: boolean;
  readonly parentAgentTitle?: string | null;
}

export interface TopBarDisplayModel {
  readonly mode: TopBarHeaderMode;
  readonly titleKind: 'orbit' | 'pa' | 'new_conv' | 'text';
  readonly titleText: string;
  readonly subtitleKind:
    | 'none'
    | 'hosts_count'
    | 'network_offline'
    | 'connecting'
    | 'offline'
    | 'subagent_parent'
    | 'worktree_branch'
    | 'host_worktree'
    | 'host_repo'
    | 'repo_branch'
    | 'repo'
    | 'host_select_project'
    | 'select_project';
  readonly subtitleText: string;
  readonly subtitleHostName: string;
  readonly subtitleTarget: string;
  readonly degradedTone: TopBarDegradedTone;
  readonly showsLeadingBack: boolean;
  readonly showsTitleChevron: boolean;
  readonly titleAction: TopBarTitleAction;
  readonly allowsScrollDivider: boolean;
  readonly showsOverviewButton: boolean;
  readonly isCwdUnset: boolean;
}

export interface TopBarSubtitleParts {
  readonly isSplit: boolean;
  readonly leadingText: string;
  readonly separator: string;
  readonly trailingText: string;
  readonly trailingIsSelectProject: boolean;
  readonly leadingFlexShrink: number;
  readonly leadingMinWidthVp: number;
  readonly trailingFlexShrink: number;
  readonly trailingMinWidthVp: number;
}

export interface SidebarProjectRowShrinkSpec {
  readonly titleFlexShrink: number;
  readonly titleMinWidthVp: number;
  readonly hostFlexShrink: number;
  readonly hostMinWidthVp: number;
}

const COMPACT_HOST_MAX_FULL_LEN: number = 18;
const IPV4_PATTERN: RegExp = /^\d{1,3}(\.\d{1,3}){3}$/;
const LOCAL_MDNS_SUFFIX: string = '.local';
const SIDEBAR_TITLE_PROTECT_MAX_UNITS: number = 6;
const SIDEBAR_TITLE_FLOOR_MIN_UNITS: number = 8;
const SIDEBAR_HOST_SHORT_MAX_UNITS: number = 4;
const SIDEBAR_HOST_FLOOR_MIN_UNITS: number = 8;
const SIDEBAR_ROW_SEGMENT_MIN_WIDTH_VP: number = 44;
const HEADER_SUBTITLE_PROTECT_MAX_UNITS: number = 5;
const HEADER_SUBTITLE_FLOOR_MIN_UNITS: number = 6;
const HEADER_SUBTITLE_LEADING_MIN_WIDTH_VP: number = 32;
const HEADER_SUBTITLE_TRAILING_MIN_WIDTH_VP: number = 36;

/**
 * Compacts long FQDN hostnames (e.g. `ip-172-31-10-220.ap-southeast-1.compute.internal` ->
 * `ip-172-31-10-220`) for narrow mobile header subtitle rows while keeping short names,
 * human-friendly custom names containing spaces, and raw IPv4/IPv6 addresses intact.
 * The full untruncated hostname remains visible inside the header workspace popover menu.
 */
export function formatCompactHeaderHostLabel(rawHostName: string): string {
  const clean = rawHostName.trim();
  if (clean.length <= COMPACT_HOST_MAX_FULL_LEN) {
    return clean;
  }
  if (clean.indexOf(' ') >= 0 || clean.indexOf(':') >= 0 || IPV4_PATTERN.test(clean)) {
    return clean;
  }
  const dotIdx = clean.indexOf('.');
  if (dotIdx >= 2) {
    return clean.slice(0, dotIdx);
  }
  return clean;
}

function compactSingleSidebarHostLabel(clean: string): string {
  const base = formatCompactHeaderHostLabel(clean);
  if (base.indexOf(' ') >= 0 || base.indexOf(':') >= 0 || IPV4_PATTERN.test(base)) {
    return base;
  }
  if (
    base.length - LOCAL_MDNS_SUFFIX.length >= 2 &&
    base.toLowerCase().endsWith(LOCAL_MDNS_SUFFIX)
  ) {
    return base.slice(0, base.length - LOCAL_MDNS_SUFFIX.length);
  }
  return base;
}

function stripSharedTrailingDomainLabels(target: string, peers: string[]): string {
  const targetParts = target.split('.');
  if (targetParts.length <= 1) {
    return target;
  }
  let sharedSuffixCount = targetParts.length - 1;
  for (let i = 0; i < peers.length; i += 1) {
    const peerParts = peers[i].split('.');
    const maxComparable = Math.min(sharedSuffixCount, peerParts.length - 1);
    let matched = 0;
    while (
      matched < maxComparable &&
      targetParts[targetParts.length - 1 - matched].toLowerCase() ===
        peerParts[peerParts.length - 1 - matched].toLowerCase()
    ) {
      matched += 1;
    }
    sharedSuffixCount = matched;
    if (sharedSuffixCount === 0) {
      return target;
    }
  }
  const kept = targetParts.slice(0, targetParts.length - sharedSuffixCount).join('.');
  return kept.length >= 2 ? kept : target;
}

/**
 * Compacts host display names for narrow sidebar rows while preserving distinguishability
 * across paired hosts:
 * - Reuses `formatCompactHeaderHostLabel` for long FQDN trimming (> 18 chars).
 * - Additionally strips a trailing case-insensitive `.local` mDNS suffix when prefix length >= 2
 *   (e.g. `MacBook-Pro.local` -> `MacBook-Pro`), leaving short non-`.local` domains, names with
 *   spaces, and IPv4/IPv6 addresses intact.
 * - When distinct entries in `peerHostNames` would collapse to the same compacted label
 *   (e.g. `dev.us-east.internal.corp` and `dev.eu-west.internal.corp`), strips only their shared
 *   trailing DNS labels (`dev.us-east` / `dev.eu-west`) or falls back to the raw trimmed name if
 *   a collision would remain.
 */
export function formatCompactSidebarHostLabel(
  rawHostName: string,
  peerHostNames: string[] = []
): string {
  const clean = rawHostName.trim();
  if (clean.length === 0) {
    return '';
  }
  const candidate = compactSingleSidebarHostLabel(clean);
  if (candidate === clean || peerHostNames.length <= 1) {
    return candidate;
  }
  const cleanLower = clean.toLowerCase();
  const candidateLower = candidate.toLowerCase();
  const collidingPeers: string[] = [];
  for (let i = 0; i < peerHostNames.length; i += 1) {
    const peerClean = peerHostNames[i].trim();
    if (peerClean.length === 0) {
      continue;
    }
    const peerLower = peerClean.toLowerCase();
    if (peerLower === cleanLower) {
      continue;
    }
    if (compactSingleSidebarHostLabel(peerClean).toLowerCase() === candidateLower) {
      collidingPeers.push(peerClean);
    }
  }
  if (collidingPeers.length === 0) {
    return candidate;
  }
  const trimmed = stripSharedTrailingDomainLabels(clean, collidingPeers);
  if (trimmed === clean) {
    return clean;
  }
  const trimmedLower = trimmed.toLowerCase();
  for (let i = 0; i < peerHostNames.length; i += 1) {
    const peerClean = peerHostNames[i].trim();
    if (peerClean.length === 0) {
      continue;
    }
    const peerLower = peerClean.toLowerCase();
    if (peerLower === cleanLower) {
      continue;
    }
    if (
      peerLower === trimmedLower ||
      compactSingleSidebarHostLabel(peerClean).toLowerCase() === trimmedLower
    ) {
      return clean;
    }
  }
  return trimmed;
}

function estimateCompactDisplayUnits(text: string): number {
  const clean = text.trim();
  let units = 0;
  for (let i = 0; i < clean.length; i += 1) {
    const code = clean.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < clean.length) {
      const next = clean.charCodeAt(i + 1);
      if (next >= 0xDC00 && next <= 0xDFFF) {
        units += 2;
        i += 1;
        continue;
      }
    }
    units += code <= 0x7F ? 1 : 2;
  }
  return units;
}

/**
 * Balances `flexShrink` weights and minimum-width floors between the project name and adjacent
 * compact host label inside `OrbitSidebarProjectRow`:
 * - Protects short project names (<= 6 display units, e.g. `Orbit`, `Agent`, `鸿蒙`) from
 *   truncating next to an ultra-long dotless host name.
 * - Assigns higher shrink weight (`2` vs `1`) to longer host labels so long project titles keep
 *   primary legibility.
 * - Avoids inflating short labels with artificial `minWidth` whitespace while keeping long labels
 *   (>= 8 display units) legible (`44 vp` floor; combined floor `110 vp` fits the narrowest
 *   `240 vp` collapsed sidebar without overflowing).
 */
export function resolveSidebarProjectRowShrink(
  projectName: string,
  hostLabel: string
): SidebarProjectRowShrinkSpec {
  const titleUnits = estimateCompactDisplayUnits(projectName);
  const hostUnits = estimateCompactDisplayUnits(hostLabel);
  if (hostUnits === 0) {
    return {
      titleFlexShrink: 1,
      titleMinWidthVp: 0,
      hostFlexShrink: 0,
      hostMinWidthVp: 0
    };
  }
  return {
    titleFlexShrink: titleUnits <= SIDEBAR_TITLE_PROTECT_MAX_UNITS ? 0 : 1,
    titleMinWidthVp: titleUnits >= SIDEBAR_TITLE_FLOOR_MIN_UNITS ? SIDEBAR_ROW_SEGMENT_MIN_WIDTH_VP : 0,
    hostFlexShrink: hostUnits <= SIDEBAR_HOST_SHORT_MAX_UNITS ? 1 : 2,
    hostMinWidthVp: hostUnits >= SIDEBAR_HOST_FLOOR_MIN_UNITS ? SIDEBAR_ROW_SEGMENT_MIN_WIDTH_VP : 0
  };
}

function buildSplitSubtitleParts(
  leadingText: string,
  separator: string,
  trailingText: string,
  trailingIsSelectProject: boolean
): TopBarSubtitleParts {
  const leadingUnits = estimateCompactDisplayUnits(leadingText);
  const trailingUnits = trailingIsSelectProject
    ? HEADER_SUBTITLE_FLOOR_MIN_UNITS
    : estimateCompactDisplayUnits(trailingText);
  return {
    isSplit: true,
    leadingText: leadingText,
    separator: separator,
    trailingText: trailingText,
    trailingIsSelectProject: trailingIsSelectProject,
    leadingFlexShrink: leadingUnits <= HEADER_SUBTITLE_PROTECT_MAX_UNITS ? 0 : 2,
    leadingMinWidthVp: leadingUnits >= HEADER_SUBTITLE_FLOOR_MIN_UNITS
      ? HEADER_SUBTITLE_LEADING_MIN_WIDTH_VP
      : 0,
    trailingFlexShrink: trailingUnits <= HEADER_SUBTITLE_PROTECT_MAX_UNITS ? 0 : 1,
    trailingMinWidthVp: trailingUnits >= HEADER_SUBTITLE_FLOOR_MIN_UNITS
      ? HEADER_SUBTITLE_TRAILING_MIN_WIDTH_VP
      : 0
  };
}

/**
 * Splits multi-segment subtitle kinds (`host_worktree`, `host_repo`, `repo_branch`,
 * `host_select_project`) so the UI can allocate higher shrink priority to the leading host/repo
 * segment, disambiguate colliding multi-host FQDNs via `formatCompactSidebarHostLabel`, and apply
 * display-unit-gated minimum-width floors without inflating short labels.
 */
export function resolveTopBarSubtitleParts(
  model: TopBarDisplayModel,
  peerHostNames: string[] = []
): TopBarSubtitleParts {
  if (model.subtitleKind === 'host_worktree') {
    const host = formatCompactSidebarHostLabel(model.subtitleHostName, peerHostNames);
    const branch = model.subtitleTarget.trim();
    if (host.length > 0 && branch.length > 0) {
      return buildSplitSubtitleParts(host, '·', branch, false);
    }
  }
  if (model.subtitleKind === 'host_repo') {
    const host = formatCompactSidebarHostLabel(model.subtitleHostName, peerHostNames);
    const repo = model.subtitleTarget.trim();
    if (host.length > 0 && repo.length > 0) {
      return buildSplitSubtitleParts(host, '/', repo, false);
    }
  }
  if (model.subtitleKind === 'repo_branch') {
    const branch = model.subtitleTarget.trim();
    const suffix = ` · ${branch}`;
    if (branch.length > 0 && model.subtitleText.endsWith(suffix)) {
      const repo = model.subtitleText.slice(0, model.subtitleText.length - suffix.length).trim();
      if (repo.length > 0) {
        return buildSplitSubtitleParts(repo, '·', branch, false);
      }
    }
  }
  if (model.subtitleKind === 'host_select_project') {
    const host = formatCompactSidebarHostLabel(model.subtitleHostName, peerHostNames);
    if (host.length > 0) {
      return buildSplitSubtitleParts(host, '·', '', true);
    }
  }
  return {
    isSplit: false,
    leadingText: '',
    separator: '',
    trailingText: model.subtitleText,
    trailingIsSelectProject: false,
    leadingFlexShrink: 0,
    leadingMinWidthVp: 0,
    trailingFlexShrink: 1,
    trailingMinWidthVp: 0
  };
}

export function isWorkspaceCwdUnset(activeCwd: string): boolean {
  const clean = activeCwd.trim();
  return clean.length === 0 || clean === '~';
}

export function resolveConnectionStateResource(state: string, viaSsh: boolean): Resource {
  if (state === 'online_direct') {
    return viaSsh ? $r('app.string.conn_ssh') : $r('app.string.conn_direct');
  }
  if (state === 'online_relay') {
    return $r('app.string.conn_relay');
  }
  if (state === 'connecting_direct' || state === 'connecting_relay') {
    return $r('app.string.conn_connecting');
  }
  return $r('app.string.conn_offline');
}

function isConnectingState(connectionState: string): boolean {
  return connectionState === 'connecting_direct' || connectionState === 'connecting_relay';
}

/**
 * Pure unified Mobile Header v2 top-bar resolver mirrored 1:1 with iOS `OrbitHeaderDisplayLogic`
 * and Android `resolveOrbitHeaderDisplayModel`:
 * - Silent when healthy (`degradedTone: 'none'`, zero green/blue online dot clutter).
 * - Never emits `'~'` anywhere in title or subtitle.
 * - Draft session keeps header middle blank (`mode: 'draft'`, `allowsScrollDivider: true`)
 *   so it never duplicates the centered Zen Launchpad readiness pills while still shielding scrolled
 *   welcome content behind the floating header veil.
 * - Personal Agent normalizes title and surfaces `hosts_count` only when multi-host (never `~`).
 * - Focused child subagent exposes `showsLeadingBack: true` and `subagent_parent` subtitle.
 */
export function resolveTopBarDisplayModel(input: TopBarDisplayInput): TopBarDisplayModel {
  const hostName = input.hostName.trim();
  const cwdUnset = isWorkspaceCwdUnset(input.activeCwd);
  const repo = cwdUnset ? '' : basenameOfPath(input.activeCwd);
  const branch = input.gitBranch.trim();
  const cleanTitle = input.currentAgentTitle.trim();
  const connecting = isConnectingState(input.connectionState);
  const networkOffline = input.isNetworkOffline === true;
  const isWorktree = input.isWorktree === true;

  if (!input.hasPairedHosts) {
    return {
      mode: 'unpaired',
      titleKind: 'orbit',
      titleText: 'Orbit',
      subtitleKind: 'none',
      subtitleText: '',
      subtitleHostName: '',
      subtitleTarget: '',
      degradedTone: 'none',
      showsLeadingBack: false,
      showsTitleChevron: false,
      titleAction: 'pair_host',
      allowsScrollDivider: true,
      showsOverviewButton: false,
      isCwdUnset: cwdUnset
    };
  }

  if (input.isShowingPaSetup) {
    return {
      mode: 'pa_setup',
      titleKind: 'pa',
      titleText: '',
      subtitleKind: input.hostCount > 1 ? 'hosts_count' : 'none',
      subtitleText: '',
      subtitleHostName: hostName,
      subtitleTarget: '',
      degradedTone: 'none',
      showsLeadingBack: false,
      showsTitleChevron: false,
      titleAction: 'none',
      allowsScrollDivider: false,
      showsOverviewButton: false,
      isCwdUnset: cwdUnset
    };
  }

  if (input.isDraft) {
    return {
      mode: 'draft',
      titleKind: 'new_conv',
      titleText: '',
      subtitleKind: 'none',
      subtitleText: '',
      subtitleHostName: hostName,
      subtitleTarget: repo,
      degradedTone: 'none',
      showsLeadingBack: false,
      showsTitleChevron: false,
      titleAction: 'none',
      allowsScrollDivider: true,
      showsOverviewButton: false,
      isCwdUnset: cwdUnset
    };
  }

  if (input.parentAgentTitle !== undefined && input.parentAgentTitle !== null) {
    const cleanParent = input.parentAgentTitle.trim();
    const titleKind: 'new_conv' | 'text' = cleanTitle.length > 0 ? 'text' : 'new_conv';
    if (networkOffline) {
      return {
        mode: 'subagent',
        titleKind: titleKind,
        titleText: cleanTitle,
        subtitleKind: 'network_offline',
        subtitleText: '',
        subtitleHostName: hostName,
        subtitleTarget: '',
        degradedTone: 'danger',
        showsLeadingBack: true,
        showsTitleChevron: false,
        titleAction: 'reconnect',
        allowsScrollDivider: true,
        showsOverviewButton: false,
        isCwdUnset: cwdUnset
      };
    }
    if (!input.isConnectionHealthy) {
      return {
        mode: 'subagent',
        titleKind: titleKind,
        titleText: cleanTitle,
        subtitleKind: connecting ? 'connecting' : 'offline',
        subtitleText: '',
        subtitleHostName: hostName,
        subtitleTarget: '',
        degradedTone: connecting ? 'connecting' : 'danger',
        showsLeadingBack: true,
        showsTitleChevron: false,
        titleAction: connecting ? 'none' : 'reconnect',
        allowsScrollDivider: true,
        showsOverviewButton: false,
        isCwdUnset: cwdUnset
      };
    }
    return {
      mode: 'subagent',
      titleKind: titleKind,
      titleText: cleanTitle,
      subtitleKind: 'subagent_parent',
      subtitleText: cleanParent,
      subtitleHostName: hostName,
      subtitleTarget: cleanParent,
      degradedTone: 'none',
      showsLeadingBack: true,
      showsTitleChevron: false,
      titleAction: 'none',
      allowsScrollDivider: true,
      showsOverviewButton: false,
      isCwdUnset: cwdUnset
    };
  }

  if (input.isPersonalAgentSession) {
    if (networkOffline) {
      return {
        mode: 'personal_agent',
        titleKind: 'pa',
        titleText: '',
        subtitleKind: 'network_offline',
        subtitleText: '',
        subtitleHostName: hostName,
        subtitleTarget: '',
        degradedTone: 'danger',
        showsLeadingBack: false,
        showsTitleChevron: false,
        titleAction: 'reconnect',
        allowsScrollDivider: true,
        showsOverviewButton: true,
        isCwdUnset: cwdUnset
      };
    }
    if (!input.isConnectionHealthy) {
      return {
        mode: 'personal_agent',
        titleKind: 'pa',
        titleText: '',
        subtitleKind: connecting ? 'connecting' : 'offline',
        subtitleText: '',
        subtitleHostName: hostName,
        subtitleTarget: '',
        degradedTone: connecting ? 'connecting' : 'danger',
        showsLeadingBack: false,
        showsTitleChevron: false,
        titleAction: connecting ? 'none' : 'reconnect',
        allowsScrollDivider: true,
        showsOverviewButton: true,
        isCwdUnset: cwdUnset
      };
    }
    return {
      mode: 'personal_agent',
      titleKind: 'pa',
      titleText: '',
      subtitleKind: input.hostCount > 1 ? 'hosts_count' : 'none',
      subtitleText: '',
      subtitleHostName: hostName,
      subtitleTarget: '',
      degradedTone: 'none',
      showsLeadingBack: false,
      showsTitleChevron: false,
      titleAction: 'none',
      allowsScrollDivider: true,
      showsOverviewButton: true,
      isCwdUnset: cwdUnset
    };
  }

  const titleKind: 'new_conv' | 'text' = cleanTitle.length > 0 ? 'text' : 'new_conv';
  if (networkOffline) {
    return {
      mode: 'active_session',
      titleKind: titleKind,
      titleText: cleanTitle,
      subtitleKind: 'network_offline',
      subtitleText: '',
      subtitleHostName: hostName,
      subtitleTarget: '',
      degradedTone: 'danger',
      showsLeadingBack: false,
      showsTitleChevron: false,
      titleAction: 'reconnect',
      allowsScrollDivider: true,
      showsOverviewButton: true,
      isCwdUnset: cwdUnset
    };
  }
  if (!input.isConnectionHealthy) {
    return {
      mode: 'active_session',
      titleKind: titleKind,
      titleText: cleanTitle,
      subtitleKind: connecting ? 'connecting' : 'offline',
      subtitleText: '',
      subtitleHostName: hostName,
      subtitleTarget: '',
      degradedTone: connecting ? 'connecting' : 'danger',
      showsLeadingBack: false,
      showsTitleChevron: false,
      titleAction: connecting ? 'none' : 'reconnect',
      allowsScrollDivider: true,
      showsOverviewButton: true,
      isCwdUnset: cwdUnset
    };
  }

  const isMultiHost = input.hostCount > 1;
  if (cwdUnset) {
    return {
      mode: 'active_session',
      titleKind: titleKind,
      titleText: cleanTitle,
      subtitleKind: hostName.length > 0 ? 'host_select_project' : 'select_project',
      subtitleText: '',
      subtitleHostName: hostName,
      subtitleTarget: '',
      degradedTone: 'none',
      showsLeadingBack: false,
      showsTitleChevron: true,
      titleAction: 'workspace_menu',
      allowsScrollDivider: true,
      showsOverviewButton: true,
      isCwdUnset: true
    };
  }

  if (isWorktree && branch.length > 0) {
    const multi = isMultiHost && hostName.length > 0;
    return {
      mode: 'active_session',
      titleKind: titleKind,
      titleText: cleanTitle,
      subtitleKind: multi ? 'host_worktree' : 'worktree_branch',
      subtitleText: multi ? `${hostName} · ${branch}` : branch,
      subtitleHostName: hostName,
      subtitleTarget: branch,
      degradedTone: 'none',
      showsLeadingBack: false,
      showsTitleChevron: true,
      titleAction: 'workspace_menu',
      allowsScrollDivider: true,
      showsOverviewButton: true,
      isCwdUnset: false
    };
  }

  if (isMultiHost && hostName.length > 0) {
    return {
      mode: 'active_session',
      titleKind: titleKind,
      titleText: cleanTitle,
      subtitleKind: 'host_repo',
      subtitleText: `${hostName} / ${repo}`,
      subtitleHostName: hostName,
      subtitleTarget: repo,
      degradedTone: 'none',
      showsLeadingBack: false,
      showsTitleChevron: true,
      titleAction: 'workspace_menu',
      allowsScrollDivider: true,
      showsOverviewButton: true,
      isCwdUnset: false
    };
  }

  if (branch.length > 0) {
    return {
      mode: 'active_session',
      titleKind: titleKind,
      titleText: cleanTitle,
      subtitleKind: 'repo_branch',
      subtitleText: `${repo} · ${branch}`,
      subtitleHostName: hostName,
      subtitleTarget: branch,
      degradedTone: 'none',
      showsLeadingBack: false,
      showsTitleChevron: true,
      titleAction: 'workspace_menu',
      allowsScrollDivider: true,
      showsOverviewButton: true,
      isCwdUnset: false
    };
  }

  return {
    mode: 'active_session',
    titleKind: titleKind,
    titleText: cleanTitle,
    subtitleKind: 'repo',
    subtitleText: repo,
    subtitleHostName: hostName,
    subtitleTarget: repo,
    degradedTone: 'none',
    showsLeadingBack: false,
    showsTitleChevron: true,
    titleAction: 'workspace_menu',
    allowsScrollDivider: true,
    showsOverviewButton: true,
    isCwdUnset: false
  };
}
