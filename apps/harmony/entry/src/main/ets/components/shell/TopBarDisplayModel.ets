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
 * - Draft session keeps header middle blank (`mode: 'draft'`, `allowsScrollDivider: false`)
 *   so it never duplicates the centered Zen Launchpad readiness pills.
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
      allowsScrollDivider: false,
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
      allowsScrollDivider: false,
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
