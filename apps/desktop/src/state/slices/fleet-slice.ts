import { isAbsoluteHostPath } from "../../lib/host-path.ts";
import { sharedDismissedGoals } from "@/components/composer/composer-goal-shelf-model";
import { readStoredPaLastVisitMap } from "@/components/personal-agent/personal-agent-briefing-model";
import type { ComposerInlineDirective } from "@/lib/slash-commands";
import {
  DRAFTS_STORAGE_KEY,
  mergeMissingDraftSlices,
  parseAndValidatePersistedDrafts,
} from "@/lib/draft-persistence";
import {
  t,
} from "@/lib/i18n";
import {
  PINNED_MANUAL_ORDER_SCOPE,
  buildRunningParentThreadKeys,
  collectVisibleSidebarThreads,
} from "@/components/sidebar/sidebar-model";
import {
  resolveAdjacentWorkspaceMember,
  resolveNextWorkspaceMemberAfterArchive,
  resolveWorkspaceDirectoryModel,
  resolveWorkspaceEntryAgentId,
  workspaceScopeKey,
} from "@/lib/workspace-navigation";
import { mergeSubsetOrder } from "@/lib/drag/drag-constants";
import {
  defaultMimeForMedia,
} from "@/lib/media-utils";
import {
  getCachedPromptImage,
  lookupRecentSentTurnImage,
} from "@/lib/prompt-image-cache";
import { scheduleIdleTask } from "@/lib/idle-schedule";
import {
  seedFallbackProviderCatalogs,
} from "@/lib/model-catalog";
import {
  sharedDisclosureStateStore,
} from "@/lib/disclosure-state";
import {
  isLocalHostCard,
  matchesProjectDirectory,
  pickFallbackDraftProjectCwd,
  projectPathScopeKey,
} from "@/lib/projects";
import { isHiddenFromSidebarCard } from "@/lib/session-tier";
import {
  SIDEBAR_DEFAULT_WIDTH_PX,
  clampSidebarPrefWidth,
} from "@/lib/workspace-layout";
import {
  type ClientThreadPrefSeed,
  type ExtractedCodeBlock,
  type FleetOverviewView,
  type GitReposInspectionView,
  type HostDetailView,
  type PromptBadge,
  PROVIDER_LIST,
  type ProviderKind,
  type SidebarProjectGroupView,
  isAgentBackgroundWaiting,
  isAgentForegroundRunning,
  isAgentSessionInFlight,
  orbitIpc,
} from "@/lib/orbit-ipc";
import {
  COMPACT_VIEWPORT_COLLAPSE_PX,
  COMPACT_VIEWPORT_EXPAND_PX,
  DUAL_SIDEBAR_RESTORE_PX,
  DUAL_SIDEBAR_YIELD_PX,
  MAX_GIT_REPOS_CACHE_ENTRIES,
  PENDING_DRAFT_CREATE_TTL_MS,
  THREAD_PREF_MIGRATION_KEY,
  basenameFromPath,
  capGitReposCache,
  captureUndoArchiveEntry,
  collectRemotelyArchivedAgentScopes,
  collectRemotelyArchivedDraftScopes,
  collectThreadAndChildAgents,
  hasCompletedOnboarding,
  isAgentErrorState,
  omitComposerScopeMaps,
  omitRecordKeys,
  omitSideQuestionScopeKeys,
  purgeThreadScopeMaps,
  resolveAvailableDraftProvider,
  revokeContextPreviewUrls,
  scheduleCoalescedGate,
  subagentArchiveKey,
  threadScopeKey,
  withBootstrapTimeout,
} from "../store-helpers";
import {
  EMPTY_SIDE_PANEL_UNSEEN_IDS,
  dropSidePanelScopes,
  promoteDraftSidePanelScope,
  rebindDraftSidePanelCwd,
  remapOptimisticSidePanelScopes,
  removeSubagentTabsFromScopes,
  resolveSidePanelScopeKey,
  switchSidePanelScope,
} from "../side-panel-scope";
import { selectPersonalAgentRef } from "../selectors/personal-agent-selectors";

const hasOwn = Object.prototype.hasOwnProperty;

function deepEqualJson(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") {
    return false;
  }
  const aIsArray = Array.isArray(a);
  if (aIsArray !== Array.isArray(b)) return false;
  if (aIsArray) {
    const arrA = a as unknown[];
    const arrB = b as unknown[];
    const len = arrA.length;
    if (len !== arrB.length) return false;
    for (let i = 0; i < len; i += 1) {
      if (!deepEqualJson(arrA[i], arrB[i])) return false;
    }
    return true;
  }
  const recA = a as Record<string, unknown>;
  const recB = b as Record<string, unknown>;
  let countA = 0;
  for (const k in recA) {
    if (!hasOwn.call(recA, k)) continue;
    countA += 1;
    if (!hasOwn.call(recB, k)) return false;
    if (!deepEqualJson(recA[k], recB[k])) return false;
  }
  let countB = 0;
  for (const k in recB) {
    if (!hasOwn.call(recB, k)) continue;
    countB += 1;
    if (countB > countA) return false;
  }
  return countA === countB;
}

function stabilizeRecord<T>(
  prev: Record<string, T> | undefined,
  next: Record<string, T> | undefined,
): Record<string, T> | undefined {
  if (prev === next) return prev;
  if (!prev || !next) return next;
  let prevKeyCount = 0;
  for (const k in prev) {
    if (hasOwn.call(prev, k)) prevKeyCount += 1;
  }
  let nextKeyCount = 0;
  let allSame = true;
  let reusedAny = false;
  let merged: Record<string, T> | null = null;
  for (const k in next) {
    if (!hasOwn.call(next, k)) continue;
    nextKeyCount += 1;
    const nextVal = next[k];
    if (hasOwn.call(prev, k) && deepEqualJson(prev[k], nextVal)) {
      reusedAny = true;
      if (merged !== null) {
        merged[k] = prev[k];
      }
    } else {
      if (merged === null) {
        merged = {};
        if (reusedAny) {
          for (const pk in next) {
            if (pk === k) break;
            if (hasOwn.call(next, pk) && hasOwn.call(prev, pk)) {
              merged[pk] = prev[pk];
            }
          }
        }
      }
      merged[k] = nextVal;
      allSame = false;
    }
  }
  if (allSame && nextKeyCount === prevKeyCount) return prev;
  if (!reusedAny) return next;
  if (merged !== null) return merged;
  // Every surviving key in `next` matched `prev`, but `prev` had extra removed keys.
  const narrowed: Record<string, T> = {};
  for (const k in next) {
    if (hasOwn.call(next, k)) {
      narrowed[k] = prev[k];
    }
  }
  return narrowed;
}

function stabilizeArrayByKey<T>(
  prev: readonly T[],
  next: readonly T[],
  keyOf: (item: T) => string,
): T[] {
  if (prev === next) return prev as T[];
  const prevLen = prev.length;
  const nextLen = next.length;
  if (prevLen === 0 || nextLen === 0) {
    return prevLen === nextLen ? (prev as T[]) : (next as T[]);
  }

  // Fast in-order path: avoids allocating `Map` and `merged` on steady-state or in-place heartbeats.
  if (prevLen === nextLen) {
    let merged: T[] | null = null;
    let reusedAny = false;
    let orderMismatchIdx = -1;
    for (let i = 0; i < nextLen; i += 1) {
      const prevItem = prev[i];
      const nextItem = next[i];
      if (keyOf(prevItem) !== keyOf(nextItem)) {
        orderMismatchIdx = i;
        break;
      }
      if (deepEqualJson(prevItem, nextItem)) {
        reusedAny = true;
        if (merged !== null) merged[i] = prevItem;
      } else {
        if (merged === null) {
          merged = prev.slice(0, nextLen);
        }
        merged[i] = nextItem;
      }
    }
    if (orderMismatchIdx === -1) {
      if (merged === null) return prev as T[];
      return reusedAny ? merged : (next as T[]);
    }
    // Fall through to keyed lookup from `orderMismatchIdx` while keeping earlier matches.
    const prevByKey = new Map<string, T>();
    for (let i = 0; i < prevLen; i += 1) {
      prevByKey.set(keyOf(prev[i]), prev[i]);
    }
    const out = merged ?? prev.slice(0, nextLen);
    for (let i = orderMismatchIdx; i < nextLen; i += 1) {
      const item = next[i];
      const prevItem = prevByKey.get(keyOf(item));
      if (prevItem !== undefined && deepEqualJson(prevItem, item)) {
        out[i] = prevItem;
        reusedAny = true;
      } else {
        out[i] = item;
      }
    }
    return reusedAny ? out : (next as T[]);
  }

  const prevByKey = new Map<string, T>();
  for (let i = 0; i < prevLen; i += 1) {
    prevByKey.set(keyOf(prev[i]), prev[i]);
  }
  let reusedAny = false;
  const merged = new Array<T>(nextLen);
  for (let i = 0; i < nextLen; i += 1) {
    const item = next[i];
    const prevItem = prevByKey.get(keyOf(item));
    if (prevItem !== undefined && deepEqualJson(prevItem, item)) {
      merged[i] = prevItem;
      reusedAny = true;
    } else {
      merged[i] = item;
    }
  }
  return reusedAny ? merged : (next as T[]);
}

const HOST_DETAIL_DEEP_EQUAL_FIELDS = [
  "discovered_projects",
  "directory_listing",
  "models_by_provider",
  "replaced_optimistic_agents",
  "quotas",
  "provider_catalogs",
  "profiles",
  "schedules",
  "connected_hosts",
  "orchestration_config",
  "orchestration_skills",
  "managed_skills",
  "keep_awake_status",
  "pending_permissions",
  "host_sync_state",
  "acp_agents",
  "artifacts",
  "goal_runs",
  "monitor_watches",
  "workflow_runs",
  "task_routing_policy",
  "effective_task_routes",
  "account_slots",
  "account_capabilities",
  "account_failover_policy",
  "active_failovers",
  "active_account_logins",
  "provider_readiness",
  "cli_install_jobs",
] as const satisfies readonly (keyof HostDetailView)[];

const HOST_DETAIL_RECORD_FIELDS = [
  "workspace_scripts",
  "provider_subagents",
  "git_repos_by_cwd",
  "workspace_boards",
  "workspace_events",
  "workspace_organize_status",
] as const satisfies readonly (keyof HostDetailView)[];

/**
 * Structural-sharing stabilizer for JSON-deserialized `HostDetailView` snapshots.
 * Reuses `prev.<field>` references whenever a sub-field is structurally identical across
 * `host_changed` heartbeats so targeted selectors preserve referential equality.
 */
export function stabilizeHostDetail(
  prev: HostDetailView | undefined,
  next: HostDetailView,
): HostDetailView {
  if (!prev || prev === next) return next;

  const host = deepEqualJson(prev.host, next.host)
    ? prev.host
    : deepEqualJson(prev.host.available_providers, next.host.available_providers)
      ? { ...next.host, available_providers: prev.host.available_providers }
      : next.host;

  const out: Record<string, unknown> = {
    ...next,
    host,
    workspaces: stabilizeArrayByKey(prev.workspaces, next.workspaces, (w) => w.workspace_id),
    agents: stabilizeArrayByKey(prev.agents, next.agents, (a) => a.agent_id),
    terminals: stabilizeArrayByKey(prev.terminals, next.terminals, (t) => t.terminal_id),
    conditional_timers:
      prev.conditional_timers && next.conditional_timers
        ? stabilizeArrayByKey(prev.conditional_timers, next.conditional_timers, (t) => t.timer_id)
        : next.conditional_timers,
  };

  let allSame =
    prev.revision === next.revision &&
    prev.last_created_agent_id === next.last_created_agent_id &&
    prev.active_terminal_id === next.active_terminal_id &&
    prev.active_terminal_slot === next.active_terminal_slot &&
    prev.routing_ready_provider_count === next.routing_ready_provider_count &&
    prev.routing_distinct_family_count === next.routing_distinct_family_count &&
    host === prev.host &&
    out.workspaces === prev.workspaces &&
    out.agents === prev.agents &&
    out.terminals === prev.terminals &&
    out.conditional_timers === prev.conditional_timers;

  for (const field of HOST_DETAIL_DEEP_EQUAL_FIELDS) {
    const stabilized = deepEqualJson(prev[field], next[field]) ? prev[field] : next[field];
    out[field] = stabilized;
    if (stabilized !== prev[field]) allSame = false;
  }
  for (const field of HOST_DETAIL_RECORD_FIELDS) {
    const stabilized = stabilizeRecord(
      prev[field] as Record<string, unknown> | undefined,
      next[field] as Record<string, unknown> | undefined,
    );
    out[field] = stabilized;
    if (stabilized !== prev[field]) allSame = false;
  }

  return allSame ? prev : (out as unknown as HostDetailView);
}
import type { OrbitStoreContext } from "../store-runtime";
import type {
  ComposerFocusOptions,
  ContextMentionItem,
  SidebarProjectSort,
  SidebarThreadFilter,
  SlashDirective,
  TerminalTabSession,
  WorktreeHandoffDialogTarget,
} from "../store-types";

function computeHostFleetSummarySignature(
  host: HostDetailView["host"] | undefined,
): string {
  if (!host) return "";
  return [
    host.display_name,
    host.connection_state,
    host.daemon_version ?? "",
    host.workspace_count,
    host.agent_count,
    host.pending_approval_count,
    host.last_error ?? "",
  ].join("\0");
}

function computeHostSidebarSignature(detail: HostDetailView | undefined): string {
  if (!detail) return "";
  const parts: string[] = [computeHostFleetSummarySignature(detail.host)];
  for (const ws of detail.workspaces) {
    parts.push(
      `w:${ws.workspace_id}:${ws.title}:${ws.cwd}:${ws.archived_at ?? ""}:${ws.is_worktree ? 1 : 0}`,
    );
  }
  for (const ag of detail.agents) {
    parts.push(
      `a:${ag.agent_id}:${ag.title}:${ag.handle ?? ""}:${ag.task_summary ?? ""}:${ag.workspace_id ?? ""}:${ag.parent_agent_id ?? ""}:${ag.background ? 1 : 0}:${ag.cwd}:${ag.provider}:${ag.status_label}:${ag.is_running ? 1 : 0}:${ag.is_awaiting_permission ? 1 : 0}:${ag.is_unread ? 1 : 0}:${ag.attention ?? ""}:${ag.has_background_tasks ? 1 : 0}:${ag.has_armed_timers ? 1 : 0}:${ag.has_running_subagents ? 1 : 0}:${ag.has_pending_async_work ? 1 : 0}:${ag.archived_at_rfc3339 ?? ""}:${ag.worktree_branch ?? ""}`,
    );
  }
  return parts.join("|");
}

export function createFleetSlice(ctx: OrbitStoreContext) {
  const {
    bumpFileLoadSeq,
    composerFocusListeners,
    detachedTerminalIds,
    dispatchDesktopNotification,
    draftPersistence,
    drainPromptQueueIfIdle,
    flushPendingSeenMarks,
    getState,
    hostSyncGates,
    initialPrefs,
    lastReportedSeenSeq,
    markThreadSeenInCore,
    maybeAutoSyncOutdatedHosts,
    notifiedTerminalGoals,
    notifyToast,
    scheduleAutoRefreshGit,
    scheduleSavePrefs,
    setState,
    sidebarSyncGate,
    stagePullGates,
    subscribeCoreEvents,
    syncAttentionIndicators,
    trackNotifiedTerminalGoal,
  } = ctx;

  // Monotonic direct-write generation tracker so a slow/in-flight `reloadHostDetail` snapshot
  // can never overwrite or delete a fresher `inspectGitRepos` result.
  let gitReposDirectWriteSeq = 0;
  const gitReposDirectWriteSeqByKey = new Map<string, number>();
  const pruneDirectGitRepoSeqs = (liveCache: Record<string, GitReposInspectionView>) => {
    if (gitReposDirectWriteSeqByKey.size <= MAX_GIT_REPOS_CACHE_ENTRIES * 2) return;
    for (const k of gitReposDirectWriteSeqByKey.keys()) {
      if (!hasOwn.call(liveCache, k)) {
        gitReposDirectWriteSeqByKey.delete(k);
      }
    }
  };

  let copyBlocksReqSeq = 0;
  const inFlightForks = new Set<string>();
  let onboardingAutoPromptChecked = false;
  const lastCapRefreshByHost = new Map<string, number>();

  const archiveSubagentTargets = (
    hostId: string,
    parentAgentId: string,
    targets: Array<{
      id: string;
      providerSubagentId?: string | null;
      childAgentId?: string | null;
    }>,
  ): void => {
    const managedIds = new Set<string>();
    const keys: string[] = [];
    for (const target of targets) {
      for (const rawId of [target.id, target.providerSubagentId, target.childAgentId]) {
        if (rawId) keys.push(subagentArchiveKey(hostId, parentAgentId, rawId));
      }
      if (
        target.childAgentId &&
        getState().hostDetails[hostId]?.agents.some((a) => a.agent_id === target.childAgentId)
      ) {
        managedIds.add(target.childAgentId);
      }
    }
    for (const cid of managedIds) ctx.actions.archiveThread(hostId, cid);
    setState(
      (s) => {
        const nextArchived = { ...s.archivedSubagents };
        for (const k of keys) nextArchived[k] = true;
        return {
          ...removeSubagentTabsFromScopes(s, hostId, parentAgentId, targets),
          archivedSubagents: nextArchived,
        };
      },
      true,
    );
  };

  return {

    async init(): Promise<void> {
      if (ctx.isInitialized()) return;
      ctx.setInitialized(true);

      // 1. One-time migration of legacy localStorage pin/seen prefs into Rust SQLite
      if (typeof window !== "undefined") {
        try {
          if (window.localStorage.getItem(THREAD_PREF_MIGRATION_KEY) !== "1") {
            const seedsByKey = new Map<string, ClientThreadPrefSeed>();
            const pinnedKeys = initialPrefs.pinnedThreadKeys ?? [];
            const seenMap = initialPrefs.seenAgentSeqs ?? {};
            const nowMs = Date.now();
            pinnedKeys.forEach((rawKey, idx) => {
              const sep = rawKey.indexOf("::");
              if (sep <= 0) return;
              const hostId = rawKey.slice(0, sep);
              const agentId = rawKey.slice(sep + 2);
              seedsByKey.set(rawKey, {
                host_id: hostId,
                agent_id: agentId,
                seen_seq: seenMap[rawKey] ?? 0,
                is_pinned: true,
                pinned_order: idx + 1,
                updated_at_ms: nowMs,
              });
            });
            for (const [rawKey, seq] of Object.entries(seenMap)) {
              if (seedsByKey.has(rawKey)) continue;
              const sep = rawKey.indexOf("::");
              if (sep <= 0) continue;
              seedsByKey.set(rawKey, {
                host_id: rawKey.slice(0, sep),
                agent_id: rawKey.slice(sep + 2),
                seen_seq: seq,
                is_pinned: false,
                pinned_order: 0,
                updated_at_ms: nowMs,
              });
            }
            if (seedsByKey.size > 0) {
              await orbitIpc.seedThreadPrefs(Array.from(seedsByKey.values())).catch(() => undefined);
            }
            window.localStorage.setItem(THREAD_PREF_MIGRATION_KEY, "1");
            scheduleSavePrefs();
          }
        } catch {
          // Ignore storage access errors
        }
      }

      // 2. Non-blocking secondary metadata bootstrap (never blocks or aborts fleet hydration).
      // Non-critical boot metadata (external editors, SSH hosts, cloud sync status, app version,
      // fallback model catalogs, slash commands) is deferred until idle or on-demand surface open.
      void (async () => {
        const [sqliteDraftJson, primaryRouterSel] = await Promise.all([
          orbitIpc.getComposerDraft(DRAFTS_STORAGE_KEY).catch(() => null),
          orbitIpc.getPrimaryRouterSelection().catch(() => null),
        ]);
        if (sqliteDraftJson) {
          const parsedSqliteDrafts = parseAndValidatePersistedDrafts(sqliteDraftJson, {
            excludeScopes: getState().archivedThreads,
          });
          const mergedDrafts = mergeMissingDraftSlices(getState(), parsedSqliteDrafts);
          if (mergedDrafts) {
            ctx.draftPersistence.restoreUpdatedAtByScope(mergedDrafts.updatedAtByScope);
            setState((s) => ({
              ...s,
              ...(mergedDrafts.composerDrafts ? { composerDrafts: mergedDrafts.composerDrafts } : {}),
              ...(mergedDrafts.pastedAttachments ? { pastedAttachments: mergedDrafts.pastedAttachments } : {}),
              ...(mergedDrafts.diffQuotes ? { diffQuotes: mergedDrafts.diffQuotes } : {}),
              ...(mergedDrafts.contextItems ? { contextItems: mergedDrafts.contextItems } : {}),
              ...(mergedDrafts.inlineMentions ? { inlineMentions: mergedDrafts.inlineMentions } : {}),
              ...(mergedDrafts.slashDirectives ? { slashDirectives: mergedDrafts.slashDirectives } : {}),
              ...(mergedDrafts.sideQuestionDrafts ? { sideQuestionDrafts: mergedDrafts.sideQuestionDrafts } : {}),
            }));
            ctx.draftPersistence.markDirty(mergedDrafts.recoveredScopes);
            ctx.emitComposerDraftChange();
            ctx.emitDraftPresenceChange();
          }
        }
        if (primaryRouterSel?.host_id) {
          setState((s) =>
            s.primaryRouterHostId === primaryRouterSel.host_id
              ? s
              : { ...s, primaryRouterHostId: primaryRouterSel.host_id },
          );
        }
        {
          const cur = getState();
          const threadManualOrderWithoutPinned: Record<string, string[]> = {};
          for (const [scope, ids] of Object.entries(cur.threadManualOrder)) {
            if (scope !== PINNED_MANUAL_ORDER_SCOPE && ids.length > 0) {
              threadManualOrderWithoutPinned[scope] = ids;
            }
          }
          const seedPatch: Parameters<typeof orbitIpc.seedUiPreferences>[0] = {};
          if (initialPrefs.sidebarProjectSort) {
            seedPatch.sidebar_sort_mode = initialPrefs.sidebarProjectSort;
          }
          if (initialPrefs.sidebarThreadFilter) {
            seedPatch.sidebar_filter_mode = initialPrefs.sidebarThreadFilter;
          }
          if (
            initialPrefs.collapsedProjectIds &&
            Object.keys(initialPrefs.collapsedProjectIds).length > 0
          ) {
            seedPatch.collapsed_project_ids = initialPrefs.collapsedProjectIds;
          }
          if (
            initialPrefs.collapsedWorkspaceIds &&
            Object.keys(initialPrefs.collapsedWorkspaceIds).length > 0
          ) {
            seedPatch.collapsed_workspace_ids = initialPrefs.collapsedWorkspaceIds;
          }
          if (
            initialPrefs.hiddenProjectKeys &&
            Object.keys(initialPrefs.hiddenProjectKeys).length > 0
          ) {
            seedPatch.hidden_project_keys = initialPrefs.hiddenProjectKeys;
          }
          if (Object.keys(threadManualOrderWithoutPinned).length > 0) {
            seedPatch.thread_manual_order = threadManualOrderWithoutPinned;
          }
          if (initialPrefs.activeTurnSendBehavior) {
            seedPatch.active_turn_send_behavior = initialPrefs.activeTurnSendBehavior;
          }
          if (
            initialPrefs.stepDisplayMode === "always_collapsed" ||
            initialPrefs.stepDisplayMode === "expand_active" ||
            initialPrefs.stepDisplayMode === "always_expanded"
          ) {
            seedPatch.step_display_mode = initialPrefs.stepDisplayMode;
          } else if (typeof initialPrefs.coalesceExploration === "boolean") {
            seedPatch.coalesce_exploration = initialPrefs.coalesceExploration;
          }
          if (
            typeof initialPrefs.draftMode === "string" &&
            initialPrefs.draftMode !== "plan"
          ) {
            seedPatch.default_session_mode = initialPrefs.draftMode;
          }
          if (initialPrefs.draftProvider) {
            seedPatch.default_provider = initialPrefs.draftProvider;
          }
          if (initialPrefs.draftModels && Object.keys(initialPrefs.draftModels).length > 0) {
            seedPatch.default_model_by_provider = initialPrefs.draftModels;
          }
          const seedProvider = initialPrefs.draftProvider ?? cur.draftProvider;
          if (initialPrefs.draftEffort !== undefined) {
            seedPatch.default_effort_by_provider = { [seedProvider]: initialPrefs.draftEffort };
          }
          if (typeof initialPrefs.draftFastMode === "boolean") {
            seedPatch.default_fast_mode_by_provider = { [seedProvider]: initialPrefs.draftFastMode };
          }
          if (typeof initialPrefs.draftUseWorktree === "boolean") {
            seedPatch.default_use_worktree = initialPrefs.draftUseWorktree;
          }
          if (typeof initialPrefs.worktreeBranchPrefix === "string") {
            seedPatch.worktree_branch_prefix = initialPrefs.worktreeBranchPrefix;
          }
          if (initialPrefs.theme) {
            seedPatch.theme_mode = initialPrefs.theme;
          }
          if (initialPrefs.locale) {
            seedPatch.locale = initialPrefs.locale;
          }
          if (typeof initialPrefs.enterToSend === "boolean") {
            seedPatch.enter_to_send = initialPrefs.enterToSend;
          }
          if (typeof initialPrefs.notifyOnApproval === "boolean") {
            seedPatch.notify_on_approval = initialPrefs.notifyOnApproval;
          }
          if (typeof initialPrefs.notifyOnTurnComplete === "boolean") {
            seedPatch.notify_on_turn_complete = initialPrefs.notifyOnTurnComplete;
          }
          if (typeof initialPrefs.notifyOnAgentError === "boolean") {
            seedPatch.notify_on_agent_error = initialPrefs.notifyOnAgentError;
          }
          if (typeof initialPrefs.notifyOnGoalFinished === "boolean") {
            seedPatch.notify_on_goal_finished = initialPrefs.notifyOnGoalFinished;
          }
          if (typeof initialPrefs.notifySoundEnabled === "boolean") {
            seedPatch.notify_sound_enabled = initialPrefs.notifySoundEnabled;
          }
          if (typeof initialPrefs.notifyQuietHoursEnabled === "boolean") {
            seedPatch.notify_quiet_hours_enabled = initialPrefs.notifyQuietHoursEnabled;
          }
          if (typeof initialPrefs.notifyQuietStartHour === "number") {
            seedPatch.notify_quiet_start_hour = initialPrefs.notifyQuietStartHour;
          }
          if (typeof initialPrefs.notifyQuietEndHour === "number") {
            seedPatch.notify_quiet_end_hour = initialPrefs.notifyQuietEndHour;
          }
          if (
            initialPrefs.customKeybindings &&
            Object.keys(initialPrefs.customKeybindings).length > 0
          ) {
            seedPatch.custom_keybindings = initialPrefs.customKeybindings;
          }
          const localDismissedGoals = sharedDismissedGoals.list();
          if (localDismissedGoals.length > 0) {
            seedPatch.dismissed_goal_ids_add = localDismissedGoals;
          }
          const localPaLastVisit = readStoredPaLastVisitMap();
          if (Object.keys(localPaLastVisit).length > 0) {
            seedPatch.pa_last_visit_ms = localPaLastVisit;
          }
          if (Object.keys(seedPatch).length > 0) {
            await orbitIpc.seedUiPreferences(seedPatch).catch(() => null);
          }
          await ctx.actions.hydrateSyncedPreferencesFromCore();
        }

        // Defer low-priority catalog/version metadata until after cold boot settles.
        scheduleIdleTask(() => {
          void (async () => {
            const curSnap = getState();
            const [version, fallbackCatalogs, slashCommands] = await Promise.all([
              curSnap.appVersion !== null
                ? Promise.resolve(curSnap.appVersion)
                : orbitIpc.getAppVersion().catch(() => null),
              orbitIpc.getFallbackProviderCatalogs().catch(() => []),
              curSnap.slashCommands.length > 0
                ? Promise.resolve(curSnap.slashCommands)
                : orbitIpc
                    .querySlashCommands({ platform: "desktop" })
                    .then((list) =>
                      list.map((d) => ({
                        id: d.id,
                        command: d.command,
                        label: d.label,
                        description: d.description,
                        shortcut_key: d.shortcut_key ?? null,
                        icon_key: d.icon_key,
                        keywords: [...(d.keywords ?? []), ...(d.aliases ?? [])],
                        desktop_only: false,
                        argument_hint: d.argument_hint ?? null,
                        skill_id: d.skill_id ?? undefined,
                      })),
                    )
                    .catch(() => []),
            ]);
            if (fallbackCatalogs.length > 0) {
              seedFallbackProviderCatalogs(fallbackCatalogs);
            }
            setState((s) => ({
              ...s,
              appVersion: s.appVersion ?? version,
              slashCommands: s.slashCommands.length > 0 ? s.slashCommands : slashCommands,
            }));
            maybeAutoSyncOutdatedHosts();

            // Sanitize persisted draft models against Rust catalog & retired-slug table
            const providers: ProviderKind[] = PROVIDER_LIST.map((p) => p.id);
            const sanitizedEntries = await Promise.all(
              providers.map(async (provider) => {
                const current = getState().draftModels[provider] ?? null;
                if (!current) return [provider, null] as const;
                const resolved = await orbitIpc
                  .resolveModelSelection({
                    host_id: null,
                    provider,
                    desired_model: current,
                    desired_effort: getState().draftEffort,
                  })
                  .catch(() => null);
                return [provider, resolved ? resolved.selected_model_id : current] as const;
              }),
            );
            const nextDraftModels = { ...getState().draftModels };
            let modelsChanged = false;
            for (const [provider, nextModel] of sanitizedEntries) {
              if (nextDraftModels[provider] !== nextModel) {
                nextDraftModels[provider] = nextModel;
                modelsChanged = true;
              }
            }
            if (modelsChanged) {
              setState((s) => ({ ...s, draftModels: nextDraftModels }), true);
            }
          })();
        }, 2500);
      })();

      // 3. Highest priority: subscribe to live core events and hydrate fleet/local host immediately
      const subscribePromise = subscribeCoreEvents();

      try {
        await withBootstrapTimeout(
          ctx.actions.reloadFleetAndHosts(true),
          "Workspace hydration",
        );
      } catch (err) {
        setState((s) =>
          s.fleetHydrated
            ? s
            : {
                ...s,
                bootstrapError: err instanceof Error ? err.message : String(err),
              },
        );
      }
      if (!getState().sidebarView) {
        ctx.actions.refreshSidebarView();
      }
      const hydratedHostId = getState().selectedHostId;
      if (hydratedHostId) {
        scheduleIdleTask(() => {
          void ctx.actions.hydrateSyncedComposerDraftsForHost(hydratedHostId);
        }, 1800);
      }
      await subscribePromise;
    },


    async retryBootstrap(): Promise<void> {
      setState((s) => ({ ...s, bootstrapError: null }));
      const subscribePromise = subscribeCoreEvents();
      try {
        await withBootstrapTimeout(
          ctx.actions.reloadFleetAndHosts(true),
          "Workspace hydration",
        );
      } catch (err) {
        setState((s) =>
          s.fleetHydrated
            ? s
            : {
                ...s,
                bootstrapError: err instanceof Error ? err.message : String(err),
              },
        );
      }
      if (!getState().sidebarView) {
        ctx.actions.refreshSidebarView();
      }
      const hydratedHostId = getState().selectedHostId;
      if (hydratedHostId) {
        scheduleIdleTask(() => {
          void ctx.actions.hydrateSyncedComposerDraftsForHost(hydratedHostId);
        }, 1800);
      }
      await subscribePromise;
    },


    refreshSidebarView(): void {
      scheduleCoalescedGate(sidebarSyncGate, async () => {
        const view = await orbitIpc.getFleetSidebar({
          sort: getState().sidebarProjectSort,
          filter: getState().sidebarThreadFilter,
          query: "",
          active_host_id: getState().selectedHostId,
          active_agent_id: getState().isDraftNewSession ? null : getState().selectedAgentId,
          active_cwd: getState().selectedWorkspaceCwd || null,
        });
        setState((s) => ({ ...s, sidebarView: view }));
      });
    },


    async reloadFleetOnly(): Promise<void> {
      const snap = await orbitIpc.getFleetOverview();
      setState((s) => {
        const nextHostId = s.selectedHostId ?? snap.hosts[0]?.host_id ?? null;
        const nextScopeKey = resolveSidePanelScopeKey({
          selectedHostId: nextHostId,
          selectedAgentId: s.selectedAgentId,
          isDraftNewSession: s.isDraftNewSession,
          hostDetails: s.hostDetails,
        });
        const scoped = switchSidePanelScope(s, nextScopeKey);
        return {
          ...scoped,
          fleet: snap,
          selectedHostId: nextHostId,
        };
      });
      syncAttentionIndicators(getState().fleet, getState().hostDetails);
      ctx.actions.refreshSidebarView();
    },


    setBrowserOffline(offline: boolean): void {
      const prev = getState().isBrowserOffline;
      if (prev === offline) return;
      setState((s) => ({ ...s, isBrowserOffline: offline }));
      if (!offline) {
        notifyToast("Back online");
        for (const h of getState().fleet.hosts) {
          if (h.connection_state === "disconnected") {
            void ctx.actions.reconnectHost(h.host_id);
          }
        }
      }
    },


    dismissVersionMismatch(hostId: string, daemonVersion: string): void {
      setState((s) => ({
        ...s,
        dismissedVersionMismatchHosts: {
          ...s.dismissedVersionMismatchHosts,
          [hostId]: daemonVersion,
        },
      }));
    },


    async reconnectHost(hostId: string): Promise<void> {
      try {
        await orbitIpc.updateHostConfig({ hostId, reconnect: true });
        await ctx.actions.reloadFleetAndHosts(false);
      } catch (err) {
        notifyToast(`Reconnect failed: ${String(err)}`);
      }
    },

    async applyRelayToAllHosts(rawRelayUrl: string): Promise<number> {
      const count = await orbitIpc.applyRelayToAllHosts(rawRelayUrl);
      await ctx.actions.reloadFleetAndHosts(false);
      return count;
    },


    async reloadFleetAndHosts(
      initialBootstrap = false,
      fleetOverviewOnly = false,
    ): Promise<void> {
      const prevBeforeFetch = getState();
      const prevFleetByHost = new Map(
        (prevBeforeFetch.fleet?.hosts ?? []).map((h) => [h.host_id, h] as const),
      );
      const snap = await orbitIpc.getFleetOverview();

      const detailEntries = await Promise.all(
        snap.hosts.map(async (h) => {
          const prevDetail = prevBeforeFetch.hostDetails[h.host_id];
          const prevHost = prevFleetByHost.get(h.host_id);
          const canReuseHydratedDetail =
            fleetOverviewOnly &&
            !initialBootstrap &&
            prevBeforeFetch.fleetHydrated &&
            Boolean(prevDetail) &&
            prevHost?.connection_state === h.connection_state &&
            prevHost?.daemon_version === h.daemon_version &&
            prevHost?.agent_count === h.agent_count &&
            prevHost?.workspace_count === h.workspace_count &&
            prevHost?.pending_approval_count === h.pending_approval_count;
          if (canReuseHydratedDetail && prevDetail) {
            return [h.host_id, null, false] as const;
          }
          const d = await orbitIpc.getHostDetail(h.host_id);
          return [h.host_id, d, true] as const;
        }),
      );

      const freshDetails: Record<string, HostDetailView> = {};
      for (const [hid, d, fetchedFresh] of detailEntries) {
        if (fetchedFresh && d) {
          freshDetails[hid] = d;
          // Fleet reload already fetched fresh host detail for `hid`; cancel redundant
          // same-frame per-host sync scheduled by a paired `HostChanged` notification.
          const hGate = hostSyncGates.get(hid);
          if (hGate && !hGate.inFlight) {
            if (hGate.rafId !== null && typeof window !== "undefined") {
              window.cancelAnimationFrame(hGate.rafId);
              hGate.rafId = null;
            }
            hGate.queued = false;
          }
        }
      }

      const prevSnap = getState();
      const previewTargetHostId = prevSnap.selectedHostId ?? snap.hosts[0]?.host_id ?? null;
      const previewActiveHostId =
        previewTargetHostId && snap.hosts.some((h) => h.host_id === previewTargetHostId)
          ? previewTargetHostId
          : (snap.hosts[0]?.host_id ?? null);
      const previewActiveDetail = previewActiveHostId
        ? (freshDetails[previewActiveHostId] ?? prevSnap.hostDetails[previewActiveHostId])
        : undefined;
      const previewNextDraftProvider = resolveAvailableDraftProvider(
        previewActiveDetail,
        prevSnap.draftProvider,
      );
      const shouldPersistPrefs = previewNextDraftProvider !== prevSnap.draftProvider;

      setState((s) => {
        const nextDetails: Record<string, HostDetailView> = {};
        for (const h of snap.hosts) {
          const hid = h.host_id;
          const prevDetail = s.hostDetails[hid];
          if (Object.prototype.hasOwnProperty.call(freshDetails, hid)) {
            nextDetails[hid] = stabilizeHostDetail(prevDetail, freshDetails[hid]);
          } else if (prevDetail) {
            nextDetails[hid] = stabilizeHostDetail(prevDetail, {
              ...prevDetail,
              host: h,
            });
          }
        }
        const prevDetailKeys = Object.keys(s.hostDetails);
        const nextDetailKeys = Object.keys(nextDetails);
        let allDetailsSame = prevDetailKeys.length === nextDetailKeys.length;
        if (allDetailsSame) {
          for (const hid of nextDetailKeys) {
            if (
              !Object.prototype.hasOwnProperty.call(s.hostDetails, hid) ||
              nextDetails[hid] !== s.hostDetails[hid]
            ) {
              allDetailsSame = false;
              break;
            }
          }
        }
        const resolvedDetails = allDetailsSame ? s.hostDetails : nextDetails;

        const targetHostId = s.selectedHostId ?? snap.hosts[0]?.host_id ?? null;
        const activeHostId =
          targetHostId && snap.hosts.some((h) => h.host_id === targetHostId)
            ? targetHostId
            : (snap.hosts[0]?.host_id ?? null);
        const activeDetail = activeHostId ? resolvedDetails[activeHostId] : undefined;

        let nextAgentId = s.isDraftNewSession ? null : s.selectedAgentId;
        let nextDraft = s.isDraftNewSession;
        if (!activeHostId) {
          nextAgentId = null;
          nextDraft = true;
        } else if (!s.isDraftNewSession && activeDetail) {
          const stillExists =
            nextAgentId &&
            !s.archivedThreads[threadScopeKey(activeHostId, nextAgentId)] &&
            activeDetail.agents.some((a) => a.agent_id === nextAgentId);
          if (!stillExists) {
            const firstVisible = activeDetail.agents.find(
              (a) =>
                !a.parent_agent_id &&
                !a.background &&
                !a.archived_at_rfc3339 &&
                !s.archivedThreads[threadScopeKey(activeHostId, a.agent_id)],
            );
            nextAgentId = firstVisible?.agent_id ?? null;
            nextDraft = nextAgentId === null;
          }
        }

        const activeAgent =
          !nextDraft && nextAgentId
            ? activeDetail?.agents.find((a) => a.agent_id === nextAgentId)
            : undefined;
        const nextCwd = !activeHostId
          ? "~"
          : activeAgent?.cwd ||
            pickFallbackDraftProjectCwd({
              hostId: activeHostId,
              preferredCwd: s.selectedWorkspaceCwd,
              sidebarView: s.sidebarView,
              detail: activeDetail,
              hiddenProjectKeys: s.hiddenProjectKeys,
              pinnedProjects: snap.projects,
            });

        const nextDraftProvider = resolveAvailableDraftProvider(activeDetail, s.draftProvider);

        const activeScopeKey =
          !nextDraft && activeHostId && nextAgentId
            ? threadScopeKey(activeHostId, nextAgentId)
            : null;
        const remotelyArchivedDraftKeys = collectRemotelyArchivedDraftScopes(
          s,
          Object.entries(resolvedDetails),
          activeScopeKey,
        );
        const remotelyArchivedAgents = collectRemotelyArchivedAgentScopes(
          Object.entries(resolvedDetails),
          activeScopeKey,
        );
        let scoped =
          remotelyArchivedAgents.keys.size > 0
            ? dropSidePanelScopes(s, remotelyArchivedAgents.keys, remotelyArchivedAgents.agents)
            : s;
        const nextScopeKey = resolveSidePanelScopeKey({
          selectedHostId: activeHostId,
          selectedAgentId: nextAgentId,
          isDraftNewSession: nextDraft,
          hostDetails: resolvedDetails,
          archivedThreads: s.archivedThreads,
        });
        scoped = switchSidePanelScope(scoped, nextScopeKey);

        return {
          ...scoped,
          fleet: snap,
          fleetHydrated: true,
          bootstrapError: null,
          hostDetails: resolvedDetails,
          selectedHostId: activeHostId,
          selectedAgentId: nextAgentId,
          selectedWorkspaceCwd: nextCwd,
          isDraftNewSession: nextDraft,
          draftProvider: nextDraftProvider,
          ...(remotelyArchivedDraftKeys.size > 0
            ? omitComposerScopeMaps(s, remotelyArchivedDraftKeys)
            : {}),
        };
      }, shouldPersistPrefs);

      syncAttentionIndicators(getState().fleet, getState().hostDetails);
      ctx.actions.refreshSidebarView();

      if (initialBootstrap && !onboardingAutoPromptChecked) {
        onboardingAutoPromptChecked = true;
        if (!hasCompletedOnboarding() && getState().activeView === "workspace") {
          const hasAnyActiveConversation =
            getState().fleet.hosts.some((h) => h.agent_count > 0) ||
            Object.values(getState().hostDetails).some((detail) =>
              detail.agents.some((ag) => !ag.archived_at_rfc3339),
            );
          if (!hasAnyActiveConversation) {
            setState((s) => ({ ...s, onboardingOpen: true }));
          }
        }
      }

      const afterState = getState();
      if (afterState.selectedHostId) {
        if (initialBootstrap) {
          scheduleIdleTask(() => {
            const cur = getState();
            if (cur.selectedHostId) {
              void orbitIpc.refreshQuotas(cur.selectedHostId);
            }
          }, 2500);
          if (afterState.selectedWorkspaceCwd && afterState.selectedWorkspaceCwd !== "~") {
            const activeTab = afterState.sidePanelTabs.find(
              (tab) => tab.id === afterState.activeSidePanelTabId,
            );
            const gitSurfaceVisible =
              afterState.sidePanelOpen &&
              (activeTab?.kind === "review" || activeTab?.kind === "files");
            if (gitSurfaceVisible) {
              void ctx.actions.refreshGit(
                afterState.selectedHostId,
                afterState.selectedWorkspaceCwd,
                null,
                afterState.diffStaged,
              );
            }
          }
        }
        if (afterState.selectedAgentId && !afterState.isDraftNewSession) {
          const tlKey = `${afterState.selectedHostId}::${afterState.selectedAgentId}`;
          const activeAg = afterState.hostDetails[afterState.selectedHostId]?.agents.find(
            (a) => a.agent_id === afterState.selectedAgentId,
          );
          if (activeAg) {
            markThreadSeenInCore(afterState.selectedHostId, afterState.selectedAgentId, activeAg.latest_seq);
          }
          if (initialBootstrap || !afterState.stages[tlKey]) {
            void orbitIpc.openAgentTimeline(afterState.selectedHostId, afterState.selectedAgentId);
            if (initialBootstrap) {
              const bootHostId = afterState.selectedHostId;
              const bootAgentId = afterState.selectedAgentId;
              scheduleIdleTask(() => {
                void orbitIpc.listProviderSubagents(bootHostId, bootAgentId);
              }, 1500);
            } else {
              void orbitIpc.listProviderSubagents(afterState.selectedHostId, afterState.selectedAgentId);
            }
            void ctx.actions.pullStageDelta(afterState.selectedHostId, afterState.selectedAgentId, true);
          }
        }
      }
      maybeAutoSyncOutdatedHosts();
    },


    async refreshHostCapabilities(hostId: string, force = false): Promise<void> {
      if (!hostId) return;
      const now = Date.now();
      const prev = lastCapRefreshByHost.get(hostId) ?? 0;
      if (!force && now - prev < 5_000) return;
      lastCapRefreshByHost.set(hostId, now);
      try {
        await orbitIpc.refreshHostCapabilities(hostId, force);
        await ctx.actions.reloadHostDetail(hostId, true);
      } catch {
        // Older daemon or transient offline host: fall back quietly
      }
    },

    async reloadHostDetail(hostId: string, includeFleetOverview = false): Promise<void> {
      const prevBeforeFetch = getState().hostDetails[hostId];
      const directWriteSeqAtStart = gitReposDirectWriteSeq;
      let overview: FleetOverviewView | null = null;
      let detail: HostDetailView | null = null;
      if (includeFleetOverview) {
        [detail, overview] = await Promise.all([
          orbitIpc.getHostDetail(hostId),
          orbitIpc.getFleetOverview(),
        ]);
      } else {
        detail = await orbitIpc.getHostDetail(hostId);
        if (
          detail &&
          computeHostFleetSummarySignature(prevBeforeFetch?.host) !==
            computeHostFleetSummarySignature(detail.host)
        ) {
          overview = await orbitIpc.getFleetOverview().catch(() => null);
        }
      }
      if (!detail) return;

      const curSnap = getState();
      const prevHostDetail = curSnap.hostDetails[hostId];
      const prevAgents = prevHostDetail?.agents ?? [];
      const sidebarMetadataChanged =
        includeFleetOverview ||
        !curSnap.sidebarView ||
        computeHostSidebarSignature(prevHostDetail) !== computeHostSidebarSignature(detail);

      let settledGitRefreshCwd: string | null = null;
      if (curSnap.selectedHostId === hostId && !curSnap.isDraftNewSession && curSnap.selectedAgentId) {
        const selId = curSnap.selectedAgentId;
        const prevActive = prevAgents.find((a) => a.agent_id === selId);
        const nextActive = detail.agents.find((a) => a.agent_id === selId);
        const activeTurnSettled =
          isAgentForegroundRunning(prevActive) && !isAgentForegroundRunning(nextActive);
        const childSubagentSettled = detail.agents.some((nextAg) => {
          if (nextAg.parent_agent_id !== selId) return false;
          const prevAg = prevAgents.find((p) => p.agent_id === nextAg.agent_id);
          return isAgentForegroundRunning(prevAg) && !isAgentForegroundRunning(nextAg);
        });
        const prevProviderSubs = prevHostDetail?.provider_subagents?.[selId] ?? [];
        const nextProviderSubs = detail.provider_subagents?.[selId] ?? [];
        const providerSubagentSettled = nextProviderSubs.some((nextPs) => {
          if (
            nextPs.status !== "completed" &&
            nextPs.status !== "failed" &&
            nextPs.status !== "canceled" &&
            nextPs.status !== "stopped"
          ) {
            return false;
          }
          const prevPs = prevProviderSubs.find((p) => p.subagent_id === nextPs.subagent_id);
          return !prevPs || prevPs.status === "running";
        });
        if (activeTurnSettled || childSubagentSettled || providerSubagentSettled) {
          settledGitRefreshCwd = nextActive?.cwd || curSnap.selectedWorkspaceCwd || null;
        }
      }
      const pendingDraft = ctx.getPendingDraftCreate();
      if (
        pendingDraft &&
        Date.now() - pendingDraft.startedAt > PENDING_DRAFT_CREATE_TTL_MS
      ) {
        ctx.setPendingDraftCreate(null);
      }
      const freshPendingDraft = ctx.getPendingDraftCreate();
      const awaitingDraftForHost =
        freshPendingDraft !== null && freshPendingDraft.hostId === hostId;
      const newestCreated =
        curSnap.selectedHostId === hostId && curSnap.isDraftNewSession && awaitingDraftForHost
          ? (freshPendingDraft?.optimisticAgentId
              ? detail.agents.find((a) => a.agent_id === freshPendingDraft?.optimisticAgentId)
              : undefined) ??
            detail.agents.find(
              (a) =>
                !a.parent_agent_id &&
                !a.background &&
                !prevAgents.some((p) => p.agent_id === a.agent_id),
            )
          : undefined;
      if (newestCreated) {
        ctx.setPendingDraftCreate(null);
      }

      for (const nextAg of detail.agents) {
        const prevAg = prevAgents.find((p) => p.agent_id === nextAg.agent_id);
        const isTopLevelSession = !nextAg.parent_agent_id && !nextAg.background;
        const prevInFlight = isAgentSessionInFlight(prevAg);
        const nextInFlight = isAgentSessionInFlight(nextAg);
        const settledWithCompletion =
          nextAg.attention === "finished" ||
          // Legacy fallback for older remote daemons that don't emit `attention`
          (nextAg.attention === undefined && isAgentForegroundRunning(prevAg));
        if (
          getState().notifyOnTurnComplete &&
          isTopLevelSession &&
          prevInFlight &&
          !nextInFlight &&
          settledWithCompletion &&
          !nextAg.is_awaiting_permission &&
          !isAgentErrorState(nextAg)
        ) {
          dispatchDesktopNotification({
            title: `Orbit · ${detail.host.display_name}`,
            body: `Completed: ${nextAg.title}`,
            hostId,
            agentId: nextAg.agent_id,
            tag: `orbit-done-${hostId}-${nextAg.agent_id}`,
          });
        } else if (
          getState().notifyOnAgentError &&
          prevAg !== undefined &&
          !isAgentErrorState(prevAg) &&
          isAgentErrorState(nextAg)
        ) {
          dispatchDesktopNotification({
            title: `Orbit · ${detail.host.display_name}`,
            body: `Agent error: ${nextAg.title}`,
            hostId,
            agentId: nextAg.agent_id,
            tag: `orbit-error-${hostId}-${nextAg.agent_id}`,
            tone: "error",
          });
        }
      }

      const prevGoals = getState().hostDetails[hostId]?.goal_runs ?? [];
      const nextGoals = detail.goal_runs ?? [];
      const liveGoalKeysForHost = new Set(nextGoals.map((g) => `${hostId}::${g.goal_id}`));
      const hostGoalPrefix = `${hostId}::`;
      for (const existingKey of Array.from(notifiedTerminalGoals)) {
        if (existingKey.startsWith(hostGoalPrefix) && !liveGoalKeysForHost.has(existingKey)) {
          notifiedTerminalGoals.delete(existingKey);
        }
      }
      for (const nextGoal of nextGoals) {
        const gKey = `${hostId}::${nextGoal.goal_id}`;
        const isTerminal =
          nextGoal.status === "succeeded" ||
          nextGoal.status === "failed" ||
          nextGoal.status === "canceled";
        if (!isTerminal) {
          notifiedTerminalGoals.delete(gKey);
          continue;
        }
        const prevGoal = prevGoals.find((g) => g.goal_id === nextGoal.goal_id);
        const wasActive =
          prevGoal !== undefined &&
          (prevGoal.status === "running" ||
            prevGoal.status === "verifying" ||
            prevGoal.status === "paused");
        if (getState().notifyOnGoalFinished && wasActive && !notifiedTerminalGoals.has(gKey)) {
          trackNotifiedTerminalGoal(gKey);
          dispatchDesktopNotification({
            title: `Orbit · ${detail.host.display_name}`,
            body: `Goal ${nextGoal.status}: ${nextGoal.objective}`,
            hostId,
            agentId: nextGoal.agent_id,
            tag: `orbit-goal-${hostId}-${nextGoal.goal_id}`,
          });
        }
      }

      let viewedAgentLatestSeq: number | null = null;
      let viewedAgentIdToMark: string | null = null;
      let viewedAgentWasUnread = false;
      let newlyAttachedTerminal: { tabKey: string; terminalId: string } | null = null;

      for (const ag of detail.agents) {
        if (ag.is_unread) {
          lastReportedSeenSeq.delete(threadScopeKey(hostId, ag.agent_id));
        }
      }

      setState((s) => {
        const prevDetail = s.hostDetails[hostId];
        const stabilizedDetail = stabilizeHostDetail(prevDetail, detail);
        const nextDetails =
          stabilizedDetail === prevDetail
            ? s.hostDetails
            : { ...s.hostDetails, [hostId]: stabilizedDetail };
        const replacedMap = detail.replaced_optimistic_agents ?? {};
        const replacedEntries = Object.entries(replacedMap);
        const resolveReplacedAgentId = (id: string | null): string | null => {
          if (!id || replacedEntries.length === 0) return id;
          let cur = id;
          for (let i = 0; i < 4 && replacedMap[cur]; i += 1) {
            cur = replacedMap[cur];
          }
          return cur;
        };
        const remapScopedRecord = <T>(rec: Record<string, T>): Record<string, T> => {
          if (replacedEntries.length === 0) return rec;
          let changed = false;
          let nextRec: Record<string, T> | null = null;
          for (const [optId, realId] of replacedEntries) {
            const oldKey = `${hostId}::${optId}`;
            const newKey = `${hostId}::${realId}`;
            if (oldKey in rec) {
              if (nextRec === null) nextRec = { ...rec };
              if (!(newKey in nextRec)) {
                nextRec[newKey] = nextRec[oldKey];
              }
              delete nextRec[oldKey];
              changed = true;
            }
          }
          return changed && nextRec !== null ? nextRec : rec;
        };

        let nextAgentId = s.selectedHostId === hostId ? resolveReplacedAgentId(s.selectedAgentId) : s.selectedAgentId;
        if (s.selectedHostId === hostId && s.selectedAgentId && nextAgentId && nextAgentId !== s.selectedAgentId) {
          sharedDisclosureStateStore.migrateAgent(s.selectedAgentId, nextAgentId);
        }
        let nextDraft = s.isDraftNewSession;
        let nextCwd = s.selectedWorkspaceCwd;

        if (newestCreated) {
          nextAgentId = newestCreated.agent_id;
          nextDraft = false;
          nextCwd = newestCreated.cwd;
        } else if (s.selectedHostId === hostId && !s.isDraftNewSession) {
          if (
            !nextAgentId ||
            s.archivedThreads[threadScopeKey(hostId, nextAgentId)] ||
            !detail.agents.some((a) => a.agent_id === nextAgentId)
          ) {
            const prevOptId =
              nextAgentId &&
              nextAgentId.startsWith("opt_") &&
              !detail.agents.some((a) => a.agent_id === nextAgentId)
                ? nextAgentId
                : null;
            const firstVisible = detail.agents.find(
              (a) =>
                !a.parent_agent_id &&
                !a.background &&
                !a.archived_at_rfc3339 &&
                !s.archivedThreads[threadScopeKey(hostId, a.agent_id)],
            );
            nextAgentId = firstVisible?.agent_id ?? null;
            nextDraft = nextAgentId === null;
            if (prevOptId && nextAgentId && !nextAgentId.startsWith("opt_")) {
              sharedDisclosureStateStore.migrateAgent(prevOptId, nextAgentId);
            }
          }
        }

        if (s.workspacePanel === "conversation" && !nextDraft && s.selectedHostId === hostId && nextAgentId) {
          const viewed = detail.agents.find((a) => a.agent_id === nextAgentId);
          if (viewed) {
            viewedAgentIdToMark = viewed.agent_id;
            viewedAgentLatestSeq = viewed.latest_seq;
            viewedAgentWasUnread = Boolean(viewed.is_unread || viewed.attention === "manual_unread");
          }
        }

        // Prune exited terminals from the detached suppression set for this host
        const livePrefix = `${hostId}::`;
        const liveTermIds = new Set(detail.terminals.map((t) => t.terminal_id));
        for (const detachedKey of detachedTerminalIds) {
          if (detachedKey.startsWith(livePrefix)) {
            const tid = detachedKey.slice(livePrefix.length);
            if (!liveTermIds.has(tid)) {
              detachedTerminalIds.delete(detachedKey);
            }
          }
        }

        // Sync attached terminal tab metadata only when the server terminal is still live
        let nextTabs = s.terminalTabs;
        let nextActiveTab = s.activeTerminalTabKey;
        if (
          detail.active_terminal_id &&
          !detachedTerminalIds.has(`${hostId}::${detail.active_terminal_id}`)
        ) {
          const termMeta = detail.terminals.find((t) => t.terminal_id === detail.active_terminal_id);
          if (termMeta) {
            const tabKey = `${hostId}::slot-${detail.active_terminal_slot}`;
            const existingIdx = nextTabs.findIndex((t) => t.key === tabKey);
            const entry: TerminalTabSession = {
              key: tabKey,
              hostId,
              terminalId: detail.active_terminal_id,
              slot: detail.active_terminal_slot,
              cwd: termMeta.cwd || nextCwd,
              title: termMeta.title || "shell",
            };
            if (existingIdx >= 0) {
              const existing = nextTabs[existingIdx];
              if (
                existing.terminalId !== entry.terminalId ||
                existing.slot !== entry.slot ||
                existing.cwd !== entry.cwd ||
                existing.title !== entry.title
              ) {
                nextTabs = [...nextTabs];
                nextTabs[existingIdx] = entry;
                if (existing.terminalId !== entry.terminalId) {
                  newlyAttachedTerminal = { tabKey, terminalId: detail.active_terminal_id };
                }
              }
            } else {
              nextTabs = [...nextTabs, entry];
              nextActiveTab = tabKey;
              newlyAttachedTerminal = { tabKey, terminalId: detail.active_terminal_id };
            }
          }
        }

        const nextDraftProvider =
          s.selectedHostId === hostId
            ? resolveAvailableDraftProvider(detail, s.draftProvider)
            : s.draftProvider;

        const activeScopeKey =
          !nextDraft && s.selectedHostId && nextAgentId
            ? threadScopeKey(s.selectedHostId, nextAgentId)
            : null;
        const remotelyArchivedDraftKeys = collectRemotelyArchivedDraftScopes(
          s,
          [[hostId, detail]],
          activeScopeKey,
        );
        const remotelyArchivedAgents = collectRemotelyArchivedAgentScopes(
          [[hostId, detail]],
          activeScopeKey,
        );

        const nextHostId = overview
          ? (s.selectedHostId ?? overview.hosts[0]?.host_id ?? null)
          : s.selectedHostId;
        let scoped =
          Object.keys(replacedMap).length > 0
            ? remapOptimisticSidePanelScopes(s, hostId, replacedMap)
            : s;
        if (remotelyArchivedAgents.keys.size > 0) {
          scoped = dropSidePanelScopes(
            scoped,
            remotelyArchivedAgents.keys,
            remotelyArchivedAgents.agents,
          );
        }
        if (newestCreated) {
          scoped = promoteDraftSidePanelScope(
            scoped,
            hostId,
            newestCreated.agent_id,
            newestCreated.cwd,
          );
        } else {
          const nextScopeKey = resolveSidePanelScopeKey({
            selectedHostId: nextHostId,
            selectedAgentId: nextAgentId,
            isDraftNewSession: nextDraft,
            hostDetails: nextDetails,
            archivedThreads: s.archivedThreads,
          });
          scoped = switchSidePanelScope(scoped, nextScopeKey);
        }

        const pruneDrafts = <T>(rec: Record<string, T>) =>
          remotelyArchivedDraftKeys.size > 0 ? omitRecordKeys(rec, remotelyArchivedDraftKeys) : rec;

        let nextGitReposCache = s.gitReposCache;
        let lastTouchedGitRepoKey: string | null = null;
        if (stabilizedDetail.git_repos_by_cwd) {
          const finalPinned = new Set<string>();
          if (nextHostId && nextCwd) {
            finalPinned.add(`${nextHostId}::${nextCwd}`);
          }
          for (const tab of scoped.sidePanelTabs) {
            const tabHost = tab.hostId ?? nextHostId;
            const tabCwd = tab.cwd ?? nextCwd;
            if (tabHost && tabCwd) {
              finalPinned.add(`${tabHost}::${tabCwd}`);
            }
          }
          const prevHostGitRepos = prevDetail?.git_repos_by_cwd;
          let clonedGitRepos = false;
          for (const [cwdKey, insp] of Object.entries(stabilizedDetail.git_repos_by_cwd)) {
            const fullKey = `${hostId}::${cwdKey}`;
            // Never let a slower in-flight host-detail snapshot overwrite a fresher direct
            // `inspectGitRepos` write.
            if ((gitReposDirectWriteSeqByKey.get(fullKey) ?? 0) > directWriteSeqAtStart) {
              continue;
            }
            // If this host's inventory entry is unchanged from its previous snapshot and was
            // only evicted locally due to cross-host capacity (and is not currently pinned),
            // skip re-inserting it so alternating multi-host heartbeats never churn or break
            // React reference stability.
            const unchangedFromPrevHostDetail = Boolean(
              prevHostGitRepos &&
                hasOwn.call(prevHostGitRepos, cwdKey) &&
                deepEqualJson(prevHostGitRepos[cwdKey], insp),
            );
            if (
              unchangedFromPrevHostDetail &&
              !finalPinned.has(fullKey) &&
              !hasOwn.call(s.gitReposCache, fullKey)
            ) {
              continue;
            }
            if (!deepEqualJson(s.gitReposCache[fullKey], insp)) {
              if (!clonedGitRepos) {
                nextGitReposCache = { ...s.gitReposCache };
                clonedGitRepos = true;
              }
              nextGitReposCache[fullKey] = insp;
              lastTouchedGitRepoKey = fullKey;
            }
          }
        }
        if (
          nextGitReposCache !== s.gitReposCache ||
          Object.keys(nextGitReposCache).length > MAX_GIT_REPOS_CACHE_ENTRIES
        ) {
          nextGitReposCache = capGitReposCache(
            nextGitReposCache,
            {
              selectedHostId: nextHostId,
              selectedWorkspaceCwd: nextCwd,
              sidePanelTabs: scoped.sidePanelTabs,
            },
            lastTouchedGitRepoKey,
          );
          pruneDirectGitRepoSeqs(nextGitReposCache);
        }

        return {
          ...scoped,
          ...(overview ? { fleet: overview, selectedHostId: nextHostId } : {}),
          hostDetails: nextDetails,
          gitReposCache: nextGitReposCache,
          selectedAgentId: nextAgentId,
          isDraftNewSession: nextDraft,
          selectedWorkspaceCwd: nextCwd,
          draftProvider: nextDraftProvider,
          terminalTabs: nextTabs,
          activeTerminalTabKey: nextActiveTab,
          stages: remapScopedRecord(s.stages),
          composerDrafts: pruneDrafts(remapScopedRecord(s.composerDrafts)),
          slashDirectives: pruneDrafts(remapScopedRecord(s.slashDirectives)),
          inlineMentions: pruneDrafts(remapScopedRecord(s.inlineMentions)),
          contextItems: remapScopedRecord(s.contextItems),
          pastedAttachments: pruneDrafts(remapScopedRecord(s.pastedAttachments)),
          diffQuotes: pruneDrafts(remapScopedRecord(s.diffQuotes)),
          sideQuestionDrafts:
            remotelyArchivedDraftKeys.size > 0
              ? omitSideQuestionScopeKeys(scoped.sideQuestionDrafts, remotelyArchivedDraftKeys)
              : scoped.sideQuestionDrafts,
        };
      });

      if (newlyAttachedTerminal !== null) {
        const attached = newlyAttachedTerminal as { tabKey: string; terminalId: string };
        ctx.actions.onTerminalTabAttached(hostId, attached.tabKey, attached.terminalId);
      }

      if (viewedAgentIdToMark !== null && viewedAgentLatestSeq !== null) {
        markThreadSeenInCore(
          hostId,
          viewedAgentIdToMark,
          viewedAgentLatestSeq,
          viewedAgentWasUnread,
        );
      }

      syncAttentionIndicators(getState().fleet, getState().hostDetails);
      if (sidebarMetadataChanged) {
        ctx.actions.refreshSidebarView();
      }
      maybeAutoSyncOutdatedHosts();
      void drainPromptQueueIfIdle(hostId, detail);

      if (settledGitRefreshCwd) {
        scheduleAutoRefreshGit(hostId, settledGitRefreshCwd, {
          delayMs: 800,
          reason: "settled",
        });
      }

      if (newestCreated) {
        void orbitIpc.openAgentTimeline(hostId, newestCreated.agent_id);
        void orbitIpc.listProviderSubagents(hostId, newestCreated.agent_id);
        void ctx.actions.pullStageDelta(hostId, newestCreated.agent_id, true);
      }
    },


    selectHost(hostId: string, opts?: { keepDraft?: boolean }): void {
      flushPendingSeenMarks();
      ctx.setPendingDraftCreate(null);
      const detail = getState().hostDetails[hostId];
      const stayInDraft = Boolean(opts?.keepDraft);
      const firstAgent = stayInDraft
        ? null
        : (detail?.agents.find(
            (a) =>
              !a.parent_agent_id &&
              !a.background &&
              !a.archived_at_rfc3339 &&
              !getState().archivedThreads[threadScopeKey(hostId, a.agent_id)],
          ) ?? null);
      const nextCwd =
        firstAgent?.cwd ??
        pickFallbackDraftProjectCwd({
          hostId,
          sidebarView: getState().sidebarView,
          detail,
          hiddenProjectKeys: getState().hiddenProjectKeys,
          pinnedProjects: getState().fleet.projects,
        });
      const nextAgentId = firstAgent?.agent_id ?? null;
      const nextIsDraft = stayInDraft || firstAgent === null;
      setState((s) => {
        const nextScopeKey = resolveSidePanelScopeKey({
          selectedHostId: hostId,
          selectedAgentId: nextAgentId,
          isDraftNewSession: nextIsDraft,
          hostDetails: s.hostDetails,
        });
        const scoped = switchSidePanelScope(s, nextScopeKey);
        return {
          ...scoped,
          activeView: "workspace",
          workspacePanel: "conversation",
          selectedHostId: hostId,
          selectedAgentId: nextAgentId,
          isDraftNewSession: nextIsDraft,
          sessionScrollNonce: s.sessionScrollNonce + 1,
          pendingJumpTarget: null,
          selectedWorkspaceCwd: nextCwd,
          selectedDiffPath: null,
          draftUseWorktreeOverride: null,
          draftWorktreeRepoPath: null,
          draftWorkspaceId: null,
          draftProvider: resolveAvailableDraftProvider(detail, s.draftProvider),
        };
      });

      ctx.actions.refreshSidebarView();
      void ctx.actions.hydrateSyncedComposerDraftsForHost(hostId);
      void orbitIpc.refreshQuotas(hostId);
      if (firstAgent) {
        const firstKey = threadScopeKey(hostId, firstAgent.agent_id);
        if (getState().stages[firstKey]) {
          ctx.recordStageKeyAccess(firstKey);
        }
        markThreadSeenInCore(hostId, firstAgent.agent_id, firstAgent.latest_seq);
        void orbitIpc.openAgentTimeline(hostId, firstAgent.agent_id);
        void orbitIpc.listProviderSubagents(hostId, firstAgent.agent_id);
        void ctx.actions.pullStageDelta(hostId, firstAgent.agent_id, false);
      }
      if (nextCwd && nextCwd !== "~") {
        void ctx.actions.refreshGit(hostId, nextCwd, null, getState().diffStaged);
        void ctx.actions.inspectGitRepos(hostId, nextCwd);
      }
    },


    selectAgent(
      hostId: string,
      agentId: string,
      jumpToSeq?: number | null,
      transitionDirection?: "prev" | "next" | null,
    ): void {
      flushPendingSeenMarks();
      ctx.setPendingDraftCreate(null);
      const detail = getState().hostDetails[hostId];
      const ag = detail?.agents.find((a) => a.agent_id === agentId);
      // Child subagents are inspected exclusively in the right Side Panel, never as a
      // standalone Main Stage view. Route any selection of a managed child to its root
      // parent thread and open the child inspector tab on the right.
      if (ag?.parent_agent_id) {
        let rootHostId = hostId;
        let rootAgentId = agentId;
        let cursor = ag;
        const visited = new Set<string>([`${hostId}::${agentId}`]);
        while (cursor?.parent_agent_id) {
          const nextHostId = cursor.parent_host_id ?? rootHostId;
          const nextAgentId = cursor.parent_agent_id;
          const visitKey = `${nextHostId}::${nextAgentId}`;
          if (visited.has(visitKey)) break;
          visited.add(visitKey);
          const parentAg = getState().hostDetails[nextHostId]?.agents.find(
            (a) => a.agent_id === nextAgentId,
          );
          if (!parentAg || parentAg.archived_at_rfc3339 || getState().archivedThreads[visitKey]) break;
          rootHostId = nextHostId;
          rootAgentId = nextAgentId;
          cursor = parentAg;
        }
        if (rootAgentId !== agentId || rootHostId !== hostId) {
          const snap = getState();
          const parentAlreadyActive =
            snap.activeView === "workspace" &&
            snap.workspacePanel === "conversation" &&
            !snap.isDraftNewSession &&
            snap.selectedHostId === rootHostId &&
            snap.selectedAgentId === rootAgentId;
          if (!parentAlreadyActive) {
            ctx.actions.selectAgent(rootHostId, rootAgentId);
          }
          ctx.actions.openSubagentTab({
            callId: ag.agent_id,
            role: ag.title || ag.agent_id,
            promptPreview: ag.task_summary ?? "",
            childAgentId: ag.agent_id,
            childHostId: hostId,
            parentHostId: rootHostId,
            parentAgentId: rootAgentId,
          });
          return;
        }
      }
      const isSwitchingThread =
        getState().activeView !== "workspace" ||
        getState().workspacePanel !== "conversation" ||
        getState().isDraftNewSession ||
        getState().selectedHostId !== hostId ||
        getState().selectedAgentId !== agentId;
      const nextCwd = ag?.cwd ?? getState().selectedWorkspaceCwd;
      const tKey = threadScopeKey(hostId, agentId);
      if (getState().stages[tKey]) {
        ctx.recordStageKeyAccess(tKey);
      }
      const seenSeq = Math.max(ag?.latest_seq ?? 0, getState().stages[tKey]?.latest_seq ?? 0);

      setState(
        (s) => {
          let nextArchived = s.archivedThreads;
          if (nextArchived[tKey]) {
            nextArchived = { ...nextArchived };
            delete nextArchived[tKey];
          }
          const nextScopeKey = resolveSidePanelScopeKey({
            selectedHostId: hostId,
            selectedAgentId: agentId,
            isDraftNewSession: false,
            hostDetails: s.hostDetails,
          });
          const scoped = switchSidePanelScope(s, nextScopeKey);
          const nextNonce = s.sessionScrollNonce + 1;
          const nextJumpTarget =
            typeof jumpToSeq === "number" && jumpToSeq > 0
              ? { hostId, agentId, seq: jumpToSeq, nonce: nextNonce }
              : null;
          let nextLastByWs = s.lastSelectedAgentByWorkspace;
          if (ag?.workspace_id && !ag.parent_agent_id) {
            const wsKey = workspaceScopeKey(hostId, ag.workspace_id);
            if (nextLastByWs[wsKey] !== agentId) {
              nextLastByWs = { ...nextLastByWs, [wsKey]: agentId };
            }
          }
          const nextDir = transitionDirection ?? null;
          return {
            ...scoped,
            activeView: "workspace",
            workspacePanel: "conversation",
            selectedHostId: hostId,
            selectedAgentId: agentId,
            isDraftNewSession: false,
            sessionScrollNonce: nextNonce,
            pendingJumpTarget: nextJumpTarget,
            selectedWorkspaceCwd: nextCwd,
            selectedDiffPath: null,
            archivedThreads: nextArchived,
            lastSelectedAgentByWorkspace: nextLastByWs,
            stageTransitionDirection: nextDir,
            stageTransitionNonce: nextDir ? s.stageTransitionNonce + 1 : s.stageTransitionNonce,
          };
        },
        true,
      );

      markThreadSeenInCore(hostId, agentId, seenSeq, true);
      ctx.actions.refreshSidebarView();
      if (isSwitchingThread) {
        ctx.actions.focusComposer({ onlyIfIdle: true });
      }
      void orbitIpc.openAgentTimeline(hostId, agentId);
      void orbitIpc.markAgentRead(hostId, agentId);
      void orbitIpc.listProviderSubagents(hostId, agentId);
      void ctx.actions.pullStageDelta(hostId, agentId, false);
      if (ag?.workspace_id) {
        const ws = detail?.workspaces.find((w) => w.workspace_id === ag.workspace_id);
        const peerCount =
          detail?.agents.filter(
            (a) => a.workspace_id === ag.workspace_id && !a.archived_at_rfc3339,
          ).length ?? 0;
        if (peerCount >= 2 || (ws?.board_revision ?? 0) > 0) {
          void ctx.actions.fetchWorkspaceBoardAndEvents(hostId, ag.workspace_id);
        }
      }
      if (nextCwd && nextCwd !== "~") {
        void ctx.actions.refreshGit(hostId, nextCwd, null, getState().diffStaged);
      }
    },


    clearPendingJumpTarget(nonce: number): void {
      setState((s) =>
        s.pendingJumpTarget && s.pendingJumpTarget.nonce === nonce
          ? { ...s, pendingJumpTarget: null }
          : s,
      );
    },


    startNewThreadDraft(
      hostId?: string,
      cwd?: string,
      prefillPrompt?: string,
      prefillSlash?: ComposerInlineDirective | null,
      workspaceId?: string | null,
    ): void {
      ctx.setPendingDraftCreate(null);
      const targetHostId = hostId ?? getState().selectedHostId ?? getState().fleet.hosts[0]?.host_id ?? null;
      const detail = targetHostId ? getState().hostDetails[targetHostId] : undefined;
      const defaultCwd =
        cwd ||
        pickFallbackDraftProjectCwd({
          hostId: targetHostId,
          preferredCwd:
            targetHostId === getState().selectedHostId ? getState().selectedWorkspaceCwd : null,
          sidebarView: getState().sidebarView,
          detail,
          hiddenProjectKeys: getState().hiddenProjectKeys,
          pinnedProjects: getState().fleet.projects,
        });

      const nextProvider = resolveAvailableDraftProvider(detail, getState().draftProvider);
      if (targetHostId) {
        void ctx.actions.refreshHostCapabilities(targetHostId, false);
      }
      const draftKey = `draft::${targetHostId ?? "none"}`;

      setState((s) => {
        const nextScopeKey = targetHostId ? `draft::${targetHostId}` : null;
        const nextDraftCwd = defaultCwd || "~";
        const scoped = rebindDraftSidePanelCwd(
          { ...switchSidePanelScope(s, nextScopeKey), isDraftNewSession: true },
          nextDraftCwd,
        );
        return {
          ...scoped,
          activeView: "workspace",
          workspacePanel: "conversation",
          selectedHostId: targetHostId,
          selectedAgentId: null,
          isDraftNewSession: true,
          pendingJumpTarget: null,
          selectedWorkspaceCwd: nextDraftCwd,
          selectedDiffPath: null,
          draftUseWorktreeOverride: null,
          draftWorktreeRepoPath: null,
          draftWorkspaceId: workspaceId ?? null,
          draftProvider: nextProvider,
          commandPaletteOpen: false,
          ...(prefillPrompt !== undefined
            ? {
                composerDrafts: {
                  ...s.composerDrafts,
                  [draftKey]: prefillPrompt,
                },
              }
            : {}),
          ...(prefillSlash !== undefined
            ? {
                slashDirectives: {
                  ...s.slashDirectives,
                  [draftKey]: prefillSlash,
                },
              }
            : {}),
        };
      });

      ctx.actions.refreshSidebarView();
      if (prefillPrompt !== undefined) {
        ctx.actions.syncComposerDraftScope(draftKey, prefillPrompt, true);
      } else if (targetHostId) {
        void ctx.actions.hydrateSyncedComposerDraftsForHost(targetHostId);
      }
      ctx.actions.focusComposer();
      if (targetHostId && defaultCwd && defaultCwd !== "~") {
        void ctx.actions.inspectGitRepos(targetHostId, defaultCwd);
      }
    },


    openAutomations(): void {
      setState((s) => ({
        ...s,
        activeView: "workspace",
        workspacePanel: "automations",
        commandPaletteOpen: false,
      }));
    },


    setPrimaryRouterHostId(hostId: string | null): void {
      setState((s) => (s.primaryRouterHostId === hostId ? s : { ...s, primaryRouterHostId: hostId }));
    },


    openGlobalOverview(): void {
      const snap = getState();
      const personalAgent = selectPersonalAgentRef(snap);

      // Refresh pending permissions across connected hosts for fresh triage accuracy
      for (const h of snap.fleet.hosts) {
        if (h.connection_state === "online_direct" || h.connection_state === "online_relay") {
          void orbitIpc.refreshPendingPermissions(h.host_id).catch(() => undefined);
        }
      }

      if (personalAgent) {
        setState((s) =>
          s.commandPaletteOpen || s.overviewPopoverOpen
            ? { ...s, commandPaletteOpen: false, overviewPopoverOpen: false }
            : s,
        );
        ctx.actions.selectAgent(personalAgent.hostId, personalAgent.agentId);
        return;
      }

      setState((s) => ({
        ...s,
        activeView: "workspace",
        workspacePanel: "overview",
        commandPaletteOpen: false,
        overviewPopoverOpen: false,
      }));
    },


    focusComposer(opts?: ComposerFocusOptions): void {
      setTimeout(() => {
        for (const fn of composerFocusListeners) {
          fn(opts);
        }
      }, 16);
    },


    onComposerFocusRequest(cb: (opts?: ComposerFocusOptions) => void): () => void {
      composerFocusListeners.add(cb);
      return () => composerFocusListeners.delete(cb);
    },


    setSelectedWorkspaceCwd(cwd: string): void {
      setState((s) => ({
        ...rebindDraftSidePanelCwd(s, cwd),
        selectedWorkspaceCwd: cwd,
        selectedDiffPath: null,
        draftUseWorktreeOverride: null,
        draftWorktreeRepoPath: null,
        draftWorkspaceId: null,
      }));
      const snap = getState();
      if (snap.selectedHostId && cwd && cwd !== "~") {
        void ctx.actions.refreshGit(snap.selectedHostId, cwd, null, snap.diffStaged);
        void ctx.actions.inspectGitRepos(snap.selectedHostId, cwd);
      }
    },


    selectProjectWorkspace(hostId: string, cwd: string): void {
      const detail = getState().hostDetails[hostId];
      setState((s) => {
        const nextAgentId = s.isDraftNewSession ? null : s.selectedAgentId;
        const nextScopeKey = resolveSidePanelScopeKey({
          selectedHostId: hostId,
          selectedAgentId: nextAgentId,
          isDraftNewSession: s.isDraftNewSession,
          hostDetails: s.hostDetails,
        });
        const scoped = rebindDraftSidePanelCwd(switchSidePanelScope(s, nextScopeKey), cwd);
        return {
          ...scoped,
          selectedHostId: hostId,
          selectedAgentId: nextAgentId,
          selectedWorkspaceCwd: cwd,
          selectedDiffPath: null,
          draftUseWorktreeOverride: null,
          draftWorktreeRepoPath: null,
          draftWorkspaceId: null,
          draftProvider: resolveAvailableDraftProvider(detail, s.draftProvider),
        };
      });
      ctx.actions.refreshSidebarView();
      void ctx.actions.ensureWorkspaceFiles(hostId, cwd);
      if (cwd && cwd !== "~") {
        void ctx.actions.refreshGit(hostId, cwd, null, getState().diffStaged);
        void ctx.actions.inspectGitRepos(hostId, cwd);
      }
    },


    jumpToNextAttentionItem(): void {
      for (const host of getState().fleet.hosts) {
        const detail = getState().hostDetails[host.host_id];
        if (!detail) continue;
        const blocked = detail.agents.find(
          (a) =>
            a.is_awaiting_permission &&
            !getState().archivedThreads[threadScopeKey(host.host_id, a.agent_id)],
        );
        if (blocked) {
          ctx.actions.selectAgent(host.host_id, blocked.agent_id);
          return;
        }
      }
      notifyToast("All agents clear — no pending approvals");
    },


    selectThreadByIndex(indexZeroBased: number): void {
      const snap = getState();
      const ordered = collectVisibleSidebarThreads({
        hosts: snap.fleet.hosts,
        sidebarView: snap.sidebarView,
        hostDetails: snap.hostDetails,
        archivedThreads: snap.archivedThreads,
        hiddenProjectKeys: snap.hiddenProjectKeys,
        threadCustomTitles: snap.threadCustomTitles,
        collapsedProjectIds: snap.collapsedProjectIds,
        collapsedWorkspaceIds: snap.collapsedWorkspaceIds,
        sidebarProjectSort: snap.sidebarProjectSort,
        threadManualOrder: snap.threadManualOrder,
        workspacePanel: snap.workspacePanel,
        isDraftNewSession: snap.isDraftNewSession,
        selectedHostId: snap.selectedHostId,
        selectedAgentId: snap.selectedAgentId,
        selectedWorkspaceCwd: snap.selectedWorkspaceCwd,
      });
      const target = ordered[indexZeroBased];
      if (target) {
        ctx.actions.selectAgent(target.hostId, target.agentId);
      }
    },


    togglePinThread(hostId: string, agentId: string): void {
      void orbitIpc.togglePinAgent(hostId, agentId).then(() => {
        ctx.actions.refreshSidebarView();
      });
    },


    renameThread(
      hostId: string,
      agentId: string,
      newTitle: string,
      opts?: { resetToAuto?: boolean },
    ): void {
      const tKey = threadScopeKey(hostId, agentId);
      if (opts?.resetToAuto) {
        setState(
          (s) => {
            if (!(tKey in s.threadCustomTitles)) return s;
            const nextTitles = { ...s.threadCustomTitles };
            delete nextTitles[tKey];
            return { ...s, threadCustomTitles: nextTitles };
          },
          true,
        );
        void orbitIpc.updateAgent({
          hostId,
          agentId,
          labels: { "orbit.title_locked": "0" },
        });
        return;
      }
      const trimmed = newTitle.trim();
      const originalTitle =
        getState().hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId)?.title ?? "";
      setState(
        (s) => {
          const nextTitles = { ...s.threadCustomTitles };
          if (!trimmed || trimmed === originalTitle) {
            delete nextTitles[tKey];
          } else {
            nextTitles[tKey] = trimmed;
          }
          return { ...s, threadCustomTitles: nextTitles };
        },
        true,
      );
      if (trimmed && trimmed !== originalTitle) {
        void orbitIpc.updateAgent({ hostId, agentId, title: trimmed });
      }
    },


    markThreadUnread(hostId: string, agentId: string): void {
      const tKey = threadScopeKey(hostId, agentId);
      const isCurrentlySelected =
        !getState().isDraftNewSession &&
        getState().selectedHostId === hostId &&
        getState().selectedAgentId === agentId;

      lastReportedSeenSeq.delete(tKey);
      if (isCurrentlySelected) {
        setState(
          (s) => {
            const scoped = switchSidePanelScope(s, `draft::${hostId}`);
            return {
              ...scoped,
              isDraftNewSession: true,
              selectedAgentId: null,
              selectedDiffPath: null,
            };
          },
          true,
        );
      }
      void orbitIpc.markAgentUnread(hostId, agentId).then(() => {
        ctx.actions.refreshSidebarView();
      });
    },


    markThreadRead(hostId: string, agentId: string): void {
      const tKey = threadScopeKey(hostId, agentId);
      const detail = getState().hostDetails[hostId];
      const ag =
        detail?.agents.find((a) => a.agent_id === agentId) ??
        getState().stages[tKey]?.agent ??
        null;
      const targetSeq = Math.max(
        ag?.latest_seq ?? 0,
        getState().stages[tKey]?.latest_seq ?? 0,
        1,
      );
      lastReportedSeenSeq.set(tKey, targetSeq);
      void Promise.all([
        orbitIpc.markAgentSeen(hostId, agentId, targetSeq),
        orbitIpc.markAgentRead(hostId, agentId),
      ]).then(() => {
        ctx.actions.refreshSidebarView();
      });
    },


    openExportDialog(hostId: string, agentId: string): void {
      setState((s) => ({
        ...s,
        exportDialogTarget: { hostId, agentId },
      }));
    },


    closeExportDialog(): void {
      setState((s) => (s.exportDialogTarget ? { ...s, exportDialogTarget: null } : s));
    },


    openWorktreeHandoffDialog(target: WorktreeHandoffDialogTarget): void {
      setState((s) => ({
        ...s,
        handoffDialogTarget: target,
      }));
    },


    closeWorktreeHandoffDialog(): void {
      setState((s) => (s.handoffDialogTarget ? { ...s, handoffDialogTarget: null } : s));
    },


    async openCopyCodeBlocksModal(hostId: string, agentId: string): Promise<void> {
      const reqSeq = ++copyBlocksReqSeq;
      let blocks: ExtractedCodeBlock[] = [];
      try {
        blocks = await orbitIpc.listAgentCodeBlocks(hostId, agentId);
      } catch {
        blocks = [];
      }
      if (
        reqSeq !== copyBlocksReqSeq ||
        getState().selectedHostId !== hostId ||
        getState().selectedAgentId !== agentId
      ) {
        return;
      }

      if (blocks.length > 0) {
        setState((s) => ({
          ...s,
          copyCodeBlocksTarget: { hostId, agentId, blocks },
        }));
        return;
      }

      // Fallback when 0 code blocks exist: copy the latest assistant reply directly.
      const tKey = threadScopeKey(hostId, agentId);
      let lastReply = "";
      const cachedStage = getState().stages[tKey];
      if (cachedStage && cachedStage.turns.length > 0) {
        for (let t = cachedStage.turns.length - 1; t >= 0 && !lastReply; t -= 1) {
          const segs = cachedStage.turns[t]?.live_segments ?? [];
          for (let sIdx = segs.length - 1; sIdx >= 0; sIdx -= 1) {
            const seg = segs[sIdx];
            if (seg?.kind === "assistant_message" && seg.item.item_type === "assistant_message") {
              const trimmed = seg.item.text.trim();
              if (trimmed) {
                lastReply = trimmed;
                break;
              }
            }
          }
        }
      }
      if (!lastReply) {
        try {
          const full = await orbitIpc.getAgentTimeline(hostId, agentId);
          if (
            reqSeq !== copyBlocksReqSeq ||
            getState().selectedHostId !== hostId ||
            getState().selectedAgentId !== agentId
          ) {
            return;
          }
          for (let i = full.items.length - 1; i >= 0; i -= 1) {
            const item = full.items[i];
            if (item?.item_type === "assistant_message") {
              const trimmed = item.text.trim();
              if (trimmed) {
                lastReply = trimmed;
                break;
              }
            }
          }
        } catch {
          // ignore fallback fetch errors
        }
      }

      if (
        reqSeq !== copyBlocksReqSeq ||
        getState().selectedHostId !== hostId ||
        getState().selectedAgentId !== agentId
      ) {
        return;
      }
      if (!lastReply) {
        notifyToast("No assistant reply or code block to copy");
        return;
      }
      try {
        await navigator.clipboard.writeText(lastReply);
        notifyToast("Copied last assistant reply");
      } catch {
        notifyToast("Failed to copy reply");
      }
    },


    closeCopyCodeBlocksModal(): void {
      copyBlocksReqSeq += 1;
      setState((s) => (s.copyCodeBlocksTarget ? { ...s, copyCodeBlocksTarget: null } : s));
    },


    async copyThread(hostId: string, agentId: string): Promise<void> {
      try {
        const exported = await orbitIpc.exportAgentTranscript(hostId, agentId, {
          format: "markdown",
          include_thinking: false,
          include_tool_calls: false,
          include_timestamps: false,
        });
        await navigator.clipboard.writeText(exported.content);
        notifyToast("Copied conversation");
        return;
      } catch {
        // Fallback for non-Tauri browser preview
      }

      const tKey = threadScopeKey(hostId, agentId);
      const sections: string[] = [];
      const cachedStage = getState().stages[tKey];
      if (cachedStage && cachedStage.turns.length > 0) {
        for (const turn of cachedStage.turns) {
          if (turn.user_prompt?.item_type === "user_prompt") {
            const txt = turn.user_prompt.text.trim();
            if (txt) sections.push(`## User\n\n${txt}`);
          }
          for (const seg of turn.live_segments) {
            if (seg.kind === "assistant_message" && seg.item.item_type === "assistant_message") {
              const txt = seg.item.text.trim();
              if (txt) sections.push(`## Assistant\n\n${txt}`);
            }
          }
        }
      } else {
        let items: Awaited<ReturnType<typeof orbitIpc.getAgentTimeline>>["items"];
        try {
          const full = await orbitIpc.getAgentTimeline(hostId, agentId);
          items = full.items;
        } catch {
          items = [];
        }
        for (const item of items) {
          if (item.item_type === "user_prompt") {
            const txt = item.text.trim();
            if (txt) sections.push(`## User\n\n${txt}`);
          } else if (item.item_type === "assistant_message") {
            const txt = item.text.trim();
            if (txt) sections.push(`## Assistant\n\n${txt}`);
          }
        }
      }

      const fallbackTitle =
        getState().threadCustomTitles[tKey] ||
        getState().hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId)?.title ||
        agentId;
      const payload = sections.length > 0 ? sections.join("\n\n---\n\n") : fallbackTitle;
      try {
        await navigator.clipboard.writeText(payload);
        notifyToast("Copied conversation");
      } catch {
        notifyToast("Failed to copy conversation");
      }
    },


    async rewindAgent(
      hostId: string,
      agentId: string,
      toBeforeSeq: number,
      restoreFiles: boolean,
      fallbackPromptText?: string,
      fallbackBadges?: readonly PromptBadge[],
      restorePaths?: string[] | null,
    ): Promise<boolean> {
      const tKey = threadScopeKey(hostId, agentId);
      // Clear queued follow-ups before calling the daemon so transitioning to Idle never auto-dispatches stale prompts
      setState((s) => {
        if (!s.queuedPrompts[tKey]?.length) return s;
        const nextQueued = { ...s.queuedPrompts };
        delete nextQueued[tKey];
        return { ...s, queuedPrompts: nextQueued };
      });

      try {
        const res = await orbitIpc.rewindAgent(
          hostId,
          agentId,
          toBeforeSeq,
          restoreFiles,
          restorePaths ?? null,
        );
        const rawFallback = (fallbackPromptText ?? "").trim();
        const rawServerPrompt = (res.restored_prompt ?? "").trim();
        const hasFallbackBadges = Boolean(fallbackBadges && fallbackBadges.length > 0);

        // Reconstruct composer attachments (images, files, media, diffs) & slash directive from the rewound prompt
        const restoredContexts: ContextMentionItem[] = [];
        let restoredSlash: SlashDirective | null = null;
        const nowToken = Date.now();
        let imageIdx = 0;

        if (fallbackBadges && fallbackBadges.length > 0) {
          for (let i = 0; i < fallbackBadges.length; i += 1) {
            const badge = fallbackBadges[i];
            if (badge.kind === "image") {
              const recent = lookupRecentSentTurnImage(
                hostId,
                agentId,
                rawFallback || rawServerPrompt,
                imageIdx,
                badge.label,
              );
              imageIdx += 1;
              const resolvedPath = badge.path?.trim() || recent?.path?.trim() || "";
              if (!resolvedPath) continue;
              const cached = getCachedPromptImage(hostId, resolvedPath);
              restoredContexts.push({
                id: `img_rw_${nowToken}_${i}`,
                kind: "image",
                filename: badge.label || basenameFromPath(resolvedPath) || "image.png",
                path: resolvedPath,
                previewUrl:
                  (cached?.status === "ready" ? cached.url : null) ?? recent?.previewUrl ?? "",
                sizeBytes: 0,
                stagedHostId: hostId,
              });
            } else if (
              badge.kind === "pdf" ||
              badge.kind === "audio" ||
              badge.kind === "video"
            ) {
              const resolvedPath = badge.path?.trim() || "";
              if (!resolvedPath) continue;
              restoredContexts.push({
                id: `${badge.kind}_rw_${nowToken}_${i}`,
                kind: "file",
                path: resolvedPath,
                filename: badge.label || basenameFromPath(resolvedPath),
                stagedHostId: hostId,
                mediaKind: badge.kind,
                mimeType: defaultMimeForMedia(badge.label || resolvedPath, badge.kind),
              });
            } else if (badge.kind === "file") {
              const resolvedPath = badge.path?.trim() || "";
              if (!resolvedPath) continue;
              const isStaged = isAbsoluteHostPath(resolvedPath);
              restoredContexts.push({
                id: `file_rw_${nowToken}_${i}`,
                kind: "file",
                path: resolvedPath,
                filename: badge.label || basenameFromPath(resolvedPath),
                ...(isStaged ? { stagedHostId: hostId } : {}),
              });
            } else if (badge.kind === "git_diff") {
              const staged = /staged/i.test(badge.label);
              restoredContexts.push({
                id: `diff_rw_${staged ? "s" : "w"}_${nowToken}_${i}`,
                kind: "git_diff",
                staged,
                label: badge.label || (staged ? "Staged Diff" : "Working Tree Diff"),
              });
            } else if (badge.kind === "slash") {
              const rawCmd = badge.label.replace(/^\//, "").trim();
              if (
                rawCmd === "plan" ||
                rawCmd === "review" ||
                rawCmd === "compact" ||
                rawCmd === "orbit" ||
                rawCmd === "orbit-handoff" ||
                rawCmd === "orbit-committee" ||
                rawCmd === "orbit-advisor"
              ) {
                restoredSlash = rawCmd;
              }
            }
          }
        }

        // If the prompt came from a legacy wire format (e.g. `Attached image file: \`/path\``) and we
        // already extracted structured badges, prefer the clean text so raw attachment markup isn't duplicated.
        const serverLooksLikeLegacyMarkup =
          hasFallbackBadges &&
          /^Attached (?:image|PDF|audio|video)? ?file:\s*`[^`]+`/m.test(rawServerPrompt);
        const restoredDraft = serverLooksLikeLegacyMarkup
          ? rawFallback
          : rawServerPrompt || rawFallback;
        const cwd = res.agent?.cwd || getState().selectedWorkspaceCwd;

        const openFileTabsToReload: Array<{ hostId: string; cwd: string; path: string }> = [];
        setState((s) => {
          let nextFileCache = s.fileViewCache;
          if (restoreFiles && res.restored_files > 0 && cwd && cwd !== "~") {
            const prefix = `${hostId}::${cwd}::`;
            nextFileCache = {};
            for (const [k, v] of Object.entries(s.fileViewCache)) {
              if (!k.startsWith(prefix)) {
                nextFileCache[k] = v;
              } else {
                bumpFileLoadSeq(k);
              }
            }
            for (const tab of s.sidePanelTabs) {
              if (tab.kind === "file" && tab.filePath && tab.hostId === hostId && tab.cwd === cwd) {
                openFileTabsToReload.push({ hostId: tab.hostId, cwd: tab.cwd, path: tab.filePath });
              }
            }
          }

          // Preserve any images/files already staged in the composer AND merge restored attachments from the rewound turn
          const existingCtxs = s.contextItems[tKey] ?? [];
          const mergedCtxs = [...existingCtxs];
          for (const item of restoredContexts) {
            const dup = mergedCtxs.some((cur) => {
              if (cur.kind === "image" && item.kind === "image") {
                return Boolean(cur.path && cur.path === item.path);
              }
              if (cur.kind === "file" && item.kind === "file") {
                return Boolean(cur.path && cur.path === item.path);
              }
              if (cur.kind === "git_diff" && item.kind === "git_diff") {
                return cur.staged === item.staged;
              }
              return false;
            });
            if (!dup) mergedCtxs.push(item);
          }

          return {
            ...s,
            fileViewCache: nextFileCache,
            rewoundSessions: { ...s.rewoundSessions, [tKey]: true },
            composerDrafts: restoredDraft
              ? { ...s.composerDrafts, [tKey]: restoredDraft }
              : s.composerDrafts,
            contextItems:
              mergedCtxs.length !== existingCtxs.length
                ? { ...s.contextItems, [tKey]: mergedCtxs }
                : s.contextItems,
            slashDirectives:
              restoredSlash && !s.slashDirectives[tKey]
                ? { ...s.slashDirectives, [tKey]: restoredSlash }
                : s.slashDirectives,
          };
        });
        draftPersistence.flushNow();

        await Promise.all([
          ctx.actions.pullStageDelta(hostId, agentId, true),
          ctx.actions.reloadHostDetail(hostId, true),
        ]);

        for (const tabInfo of openFileTabsToReload) {
          void ctx.actions.loadWorkspaceFile(tabInfo.hostId, tabInfo.cwd, tabInfo.path, true);
        }

        if (cwd && cwd !== "~") {
          void ctx.actions.refreshGit(hostId, cwd, null, getState().diffStaged);
        }

        if (res.notice) {
          notifyToast(res.notice);
        } else if (restoreFiles && res.restored_files > 0) {
          notifyToast(
            `Rewound conversation · Restored ${res.restored_files} ${res.restored_files === 1 ? "file" : "files"}`,
          );
        } else {
          notifyToast("Rewound conversation to this point");
        }

        setTimeout(() => {
          for (const fn of composerFocusListeners) {
            fn();
          }
        }, 16);
        return true;
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        notifyToast(msg || "Failed to rewind conversation");
        return false;
      }
    },


    async forkAgent(opts: {
      hostId: string;
      sourceAgentId: string;
      upToSeq?: number | null;
      worktree?: boolean;
      branch?: string;
      baseRef?: string;
      title?: string;
      initialPrompt?: string;
    }): Promise<boolean> {
      const dedupKey = `${opts.hostId}::${opts.sourceAgentId}`;
      if (inFlightForks.has(dedupKey)) {
        return false;
      }
      inFlightForks.add(dedupKey);
      try {
        const useWorktree = Boolean(
          opts.worktree || opts.branch?.trim() || opts.baseRef?.trim(),
        );
        const res = await orbitIpc.forkAgent({
          host_id: opts.hostId,
          source_agent_id: opts.sourceAgentId,
          up_to_seq: opts.upToSeq ?? null,
          target: useWorktree
            ? {
                kind: "new_worktree",
                branch: opts.branch?.trim() || null,
                base_ref: opts.baseRef?.trim() || null,
              }
            : { kind: "same_directory" },
          title: opts.title?.trim() || null,
          initial_prompt: opts.initialPrompt?.trim() || null,
        });

        await ctx.actions.reloadHostDetail(opts.hostId, true);
        ctx.actions.selectAgent(opts.hostId, res.agent.agent_id);

        if (res.workspace?.is_worktree) {
          const branchNote = res.workspace.git_branch
            ? ` · ${res.workspace.git_branch}`
            : "";
          notifyToast(`Forked in new worktree${branchNote}`);
        }

        setTimeout(() => {
          for (const fn of composerFocusListeners) {
            fn();
          }
        }, 24);
        return true;
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        notifyToast(msg || "Failed to fork conversation");
        return false;
      } finally {
        inFlightForks.delete(dedupKey);
      }
    },


    archiveThread(hostId: string, agentId: string): void {
      const tKey = threadScopeKey(hostId, agentId);
      const wasSelected =
        !getState().isDraftNewSession &&
        getState().selectedHostId === hostId &&
        getState().selectedAgentId === agentId;

      const preArchive = getState();
      const detail = preArchive.hostDetails[hostId];
      const targetAgent = detail?.agents.find((a) => a.agent_id === agentId);
      const targetWsKey = targetAgent?.workspace_id
        ? workspaceScopeKey(hostId, targetAgent.workspace_id)
        : null;
      let nextWorkspaceSiblingId: string | null = null;
      if (targetAgent?.workspace_id && !targetAgent.parent_agent_id) {
        const sidebarConvs = preArchive.sidebarView?.projects
          .filter((p) => p.host_id === hostId)
          .flatMap((p) => p.conversations);
        const runningParentThreadKeys = buildRunningParentThreadKeys(
          preArchive.hostDetails,
          preArchive.archivedThreads,
          preArchive.stageRunningSubagentMeta,
        );
        const dirModel = resolveWorkspaceDirectoryModel({
          hostId,
          workspaceId: targetAgent.workspace_id,
          hostDetail: detail ?? null,
          sidebarConversations: sidebarConvs,
          archivedThreads: preArchive.archivedThreads,
          threadCustomTitles: preArchive.threadCustomTitles,
          sidebarProjectSort: preArchive.sidebarProjectSort,
          threadManualOrder: preArchive.threadManualOrder,
          runningParentThreadKeys,
          workspacePanel: preArchive.workspacePanel,
          isDraftNewSession: preArchive.isDraftNewSession,
          selectedHostId: preArchive.selectedHostId,
          selectedAgentId: preArchive.selectedAgentId,
        });
        nextWorkspaceSiblingId =
          resolveNextWorkspaceMemberAfterArchive(dirModel.members, agentId)?.agent.agent_id ?? null;
      }

      let fallbackAgentId: string | null = null;
      if (wasSelected) {
        if (nextWorkspaceSiblingId) {
          fallbackAgentId = nextWorkspaceSiblingId;
        } else {
          const nextCandidate = detail?.agents.find(
            (a) =>
              a.agent_id !== agentId &&
              !a.parent_agent_id &&
              !a.background &&
              !a.archived_at_rfc3339 &&
              !preArchive.archivedThreads[threadScopeKey(hostId, a.agent_id)],
          );
          fallbackAgentId = nextCandidate?.agent_id ?? null;
        }
      }
      const undoEntry = captureUndoArchiveEntry(
        preArchive,
        hostId,
        agentId,
        targetAgent?.title ?? agentId,
      );
      const archivedKeySet = new Set([tKey]);
      const removedSidePanel = collectThreadAndChildAgents(preArchive.hostDetails, hostId, agentId);
      setState(
        (s) => {
          let scoped = dropSidePanelScopes(s, removedSidePanel.keys, removedSidePanel.agents);
          if (wasSelected && !fallbackAgentId) {
            scoped = switchSidePanelScope(scoped, `draft::${hostId}`, { dropCurrent: true });
          }
          let nextLastSelectedByWs = s.lastSelectedAgentByWorkspace;
          if (targetWsKey && s.lastSelectedAgentByWorkspace[targetWsKey] === agentId) {
            nextLastSelectedByWs = { ...s.lastSelectedAgentByWorkspace };
            if (nextWorkspaceSiblingId) {
              nextLastSelectedByWs[targetWsKey] = nextWorkspaceSiblingId;
            } else {
              delete nextLastSelectedByWs[targetWsKey];
            }
          }
          return {
            ...scoped,
            lastSelectedAgentByWorkspace: nextLastSelectedByWs,
            archivedThreads: {
              ...s.archivedThreads,
              [tKey]: {
                key: tKey,
                hostId,
                agentId,
                archivedAtMs: Date.now(),
              },
            },
            ...omitComposerScopeMaps(s, archivedKeySet),
            ...(wasSelected && !fallbackAgentId
              ? {
                  selectedAgentId: null,
                  isDraftNewSession: true,
                }
              : {}),
          };
        },
        true,
      );
      draftPersistence.removeScopes(archivedKeySet, true);

      void orbitIpc.archiveAgent(hostId, agentId);
      ctx.actions.refreshSidebarView();
      if (wasSelected && fallbackAgentId) {
        ctx.actions.selectAgent(hostId, fallbackAgentId);
      }
      notifyToast(t("store.conversationArchived"), undoEntry);
    },


    restoreArchivedThread(
      hostId: string,
      agentId: string,
      options?: { open?: boolean },
    ): void {
      const shouldOpen = options?.open !== false;
      const tKey = threadScopeKey(hostId, agentId);
      const targetAgent = getState().hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId);
      const keysToUnhide = new Set<string>();
      if (targetAgent?.cwd) {
        keysToUnhide.add(projectPathScopeKey(hostId, targetAgent.cwd));
        for (const proj of getState().sidebarView?.projects ?? []) {
          if (proj.host_id === hostId && matchesProjectDirectory(proj.directories, targetAgent.cwd)) {
            keysToUnhide.add(projectPathScopeKey(hostId, proj.primary_cwd));
            for (const dir of proj.directories) {
              keysToUnhide.add(projectPathScopeKey(hostId, dir));
            }
          }
        }
      }

      setState(
        (s) => {
          const nextArchived = { ...s.archivedThreads };
          delete nextArchived[tKey];
          return {
            ...s,
            archivedThreads: nextArchived,
            hiddenProjectKeys:
              keysToUnhide.size > 0
                ? omitRecordKeys(s.hiddenProjectKeys, keysToUnhide)
                : s.hiddenProjectKeys,
            lastArchivedUndo: null,
            ...(shouldOpen ? { activeView: "workspace" as const } : {}),
          };
        },
        true,
      );
      if (keysToUnhide.size > 0) {
        const unhidePatch: Record<string, boolean> = {};
        for (const k of keysToUnhide) {
          unhidePatch[k] = false;
        }
        void orbitIpc.updateUiPreferences({ hidden_project_keys: unhidePatch });
      }
      void orbitIpc.unarchiveAgent(hostId, agentId);
      ctx.actions.refreshSidebarView();
      if (shouldOpen) {
        ctx.actions.selectAgent(hostId, agentId);
      }
      notifyToast(t("store.conversationRestored"));
    },


    async deleteArchivedThreadsBatch(
      items: { hostId: string; agentId: string }[],
    ): Promise<void> {
      if (items.length === 0) return;
      const deletedThreadKeys = new Set(items.map((it) => threadScopeKey(it.hostId, it.agentId)));

      setState(
        (s) => {
          revokeContextPreviewUrls(s.contextItems, deletedThreadKeys);
          const scoped = dropSidePanelScopes(s, deletedThreadKeys, items);
          return {
            ...scoped,
            ...purgeThreadScopeMaps(s, deletedThreadKeys, { includeSideQuestions: true }),
          };
        },
        true,
      );
      draftPersistence.removeScopes(deletedThreadKeys, true);

      for (const tKey of deletedThreadKeys) {
        lastReportedSeenSeq.delete(tKey);
        stagePullGates.delete(tKey);
      }
      ctx.pruneStageKeyAccess(deletedThreadKeys);

      await Promise.allSettled(
        items.map((it) => orbitIpc.deleteAgent(it.hostId, it.agentId)),
      );
      const affectedHosts = new Set(items.map((it) => it.hostId));
      await Promise.allSettled(
        Array.from(affectedHosts).map((hid) => ctx.actions.reloadHostDetail(hid, false)),
      );
      ctx.actions.refreshSidebarView();
      notifyToast(
        items.length === 1
          ? "Deleted 1 archived conversation"
          : `Deleted ${items.length} archived conversations`,
      );
    },


    undoLastArchive(): void {
      const entry = getState().lastArchivedUndo;
      if (!entry) return;
      const tKey = threadScopeKey(entry.hostId, entry.agentId);
      const hasDraftSnapshot =
        Boolean(entry.draft) ||
        Boolean(entry.slashDirective) ||
        Boolean(entry.inlineMentions?.length) ||
        Boolean(entry.contexts?.length) ||
        Boolean(entry.pastes?.length) ||
        Boolean(entry.quotes?.length) ||
        Boolean(entry.sideQuestionDraft);

      ctx.actions.restoreArchivedThread(entry.hostId, entry.agentId);

      if (hasDraftSnapshot) {
        setState((s) => {
          const restoreStr = (rec: Record<string, string>, val?: string) =>
            !rec[tKey] && val ? { ...rec, [tKey]: val } : rec;
          const restoreArr = <T>(rec: Record<string, T[]>, val?: T[]) =>
            !(rec[tKey]?.length) && val?.length ? { ...rec, [tKey]: [...val] } : rec;
          return {
            ...s,
            composerDrafts: restoreStr(s.composerDrafts, entry.draft),
            slashDirectives:
              !s.slashDirectives[tKey] && entry.slashDirective
                ? { ...s.slashDirectives, [tKey]: entry.slashDirective }
                : s.slashDirectives,
            inlineMentions: restoreArr(s.inlineMentions, entry.inlineMentions),
            contextItems: restoreArr(s.contextItems, entry.contexts),
            pastedAttachments: restoreArr(s.pastedAttachments, entry.pastes),
            diffQuotes: restoreArr(s.diffQuotes, entry.quotes),
            sideQuestionDrafts: restoreStr(s.sideQuestionDrafts, entry.sideQuestionDraft),
          };
        });
        draftPersistence.flushNow();
      }
    },


    async detachAgent(hostId: string, agentId: string): Promise<void> {
      await orbitIpc.detachAgent(hostId, agentId);
      ctx.actions.refreshSidebarView();
      notifyToast("Detached subagent to standalone thread");
    },


    async harvestConversation(
      hostId: string,
      agentId: string,
      options?: { summaryNote?: string | null; appendToWorkspaceBoard?: boolean },
    ): Promise<void> {
      const tKey = threadScopeKey(hostId, agentId);
      const wasSelected =
        !getState().isDraftNewSession &&
        getState().selectedHostId === hostId &&
        getState().selectedAgentId === agentId;

      const detail = getState().hostDetails[hostId];
      const targetAgent = detail?.agents.find((a) => a.agent_id === agentId);
      let fallbackAgentId: string | null = null;
      if (wasSelected) {
        const nextCandidate = detail?.agents.find(
          (a) =>
            a.agent_id !== agentId &&
            !a.archived_at_rfc3339 &&
            !getState().archivedThreads[threadScopeKey(hostId, a.agent_id)],
        );
        fallbackAgentId = nextCandidate?.agent_id ?? null;
      }

      const undoEntry = captureUndoArchiveEntry(
        getState(),
        hostId,
        agentId,
        targetAgent?.title ?? agentId,
      );

      const archivedKeySet = new Set([tKey]);
      setState(
        (s) => ({
          ...s,
          archivedThreads: {
            ...s.archivedThreads,
            [tKey]: {
              key: tKey,
              hostId,
              agentId,
              archivedAtMs: Date.now(),
            },
          },
          ...omitComposerScopeMaps(s, archivedKeySet),
          ...(wasSelected && !fallbackAgentId
            ? {
                selectedAgentId: null,
                isDraftNewSession: true,
              }
            : {}),
        }),
        true,
      );
      draftPersistence.removeScopes(archivedKeySet, true);

      await orbitIpc.harvestConversation({
        hostId,
        agentId,
        summaryNote: options?.summaryNote ?? null,
        appendToWorkspaceBoard: options?.appendToWorkspaceBoard ?? true,
      });
      ctx.actions.refreshSidebarView();
      if (wasSelected && fallbackAgentId) {
        ctx.actions.selectAgent(hostId, fallbackAgentId);
      }
      notifyToast(t("overview.reclaimedToast"), undoEntry);
    },


    async deleteThreadPermanently(hostId: string, agentId: string): Promise<void> {
      const tKey = threadScopeKey(hostId, agentId);
      const keySet = new Set([tKey]);
      const wasSelected =
        !getState().isDraftNewSession &&
        getState().selectedHostId === hostId &&
        getState().selectedAgentId === agentId;

      setState(
        (s) => {
          revokeContextPreviewUrls(s.contextItems, keySet);
          const removedSidePanel = collectThreadAndChildAgents(s.hostDetails, hostId, agentId);
          let scoped = dropSidePanelScopes(s, removedSidePanel.keys, removedSidePanel.agents);
          if (wasSelected) {
            scoped = switchSidePanelScope(scoped, `draft::${hostId}`, { dropCurrent: true });
          }
          return {
            ...scoped,
            ...purgeThreadScopeMaps(s, keySet, { includeSideQuestions: true }),
            ...(wasSelected ? { selectedAgentId: null, isDraftNewSession: true } : {}),
          };
        },
        true,
      );
      draftPersistence.removeScopes([tKey], true);

      lastReportedSeenSeq.delete(tKey);
      stagePullGates.delete(tKey);
      ctx.pruneStageKeyAccess(keySet);
      await orbitIpc.deleteAgent(hostId, agentId);
      ctx.actions.refreshSidebarView();
      notifyToast(t("store.conversationDeleted"));
    },


    setSidebarViewPrefs(patch: {
      projectSort?: SidebarProjectSort;
      threadFilter?: SidebarThreadFilter;
    }): void {
      setState(
        (s) => ({
          ...s,
          sidebarProjectSort: patch.projectSort ?? s.sidebarProjectSort,
          sidebarThreadFilter: patch.threadFilter ?? s.sidebarThreadFilter,
        }),
        true,
      );
      void orbitIpc.updateUiPreferences({
        ...(patch.projectSort ? { sidebar_sort_mode: patch.projectSort } : {}),
        ...(patch.threadFilter ? { sidebar_filter_mode: patch.threadFilter } : {}),
      });
      ctx.actions.refreshSidebarView();
    },


    reorderThreads(scopeKey: string, orderedAgentIds: string[]): void {
      if (!scopeKey || orderedAgentIds.length === 0) return;
      const prevSort = getState().sidebarProjectSort;
      setState(
        (s) => ({
          ...s,
          sidebarProjectSort: "manual",
          threadManualOrder: {
            ...s.threadManualOrder,
            [scopeKey]: orderedAgentIds,
          },
        }),
        true,
      );
      void orbitIpc.updateUiPreferences({
        sidebar_sort_mode: "manual",
        thread_manual_order: { [scopeKey]: orderedAgentIds },
      });
      if (prevSort !== "manual") {
        ctx.actions.refreshSidebarView();
        notifyToast(t("sidebar.switchedToCustomOrder"));
      }
    },


    reorderPinnedThreads(orderedThreadKeys: string[]): void {
      if (orderedThreadKeys.length === 0) return;
      const mergedKeys = mergeSubsetOrder(
        getState().threadManualOrder[PINNED_MANUAL_ORDER_SCOPE],
        orderedThreadKeys,
      );
      setState(
        (s) => ({
          ...s,
          threadManualOrder: {
            ...s.threadManualOrder,
            [PINNED_MANUAL_ORDER_SCOPE]: mergedKeys,
          },
        }),
        true,
      );
      if (mergedKeys.length > 0) {
        void orbitIpc.reorderPinnedAgents(mergedKeys).then(() => {
          ctx.actions.refreshSidebarView();
        });
      }
    },


    toggleSidebar(): void {
      const isCompact = getState().isCompactViewport;
      setState(
        (s) => {
          const nextOpen = !s.sidebarOpen;
          return {
            ...s,
            sidebarOpen: nextOpen,
            sidebarAutoYieldedForSidePanel: false,
            sidebarDesktopOpenPref: s.isCompactViewport ? s.sidebarDesktopOpenPref : nextOpen,
          };
        },
        !isCompact,
      );
    },


    focusSidebarFilter(): void {
      const isCompact = getState().isCompactViewport;
      setState(
        (s) => ({
          ...s,
          sidebarOpen: true,
          sidebarAutoYieldedForSidePanel: false,
          sidebarDesktopOpenPref: s.isCompactViewport ? s.sidebarDesktopOpenPref : true,
          sidebarFilterFocusNonce: s.sidebarFilterFocusNonce + 1,
        }),
        !isCompact && !getState().sidebarOpen,
      );
    },


    openStageFind(): void {
      setState(
        (s) => ({
          ...s,
          stageFindFocusNonce: s.stageFindFocusNonce + 1,
        }),
        false,
      );
    },


    openWorkspaceDirectory(): void {
      const snap = getState();
      if (
        snap.activeView !== "workspace" ||
        snap.workspacePanel !== "conversation" ||
        snap.isDraftNewSession ||
        !snap.selectedHostId ||
        !snap.selectedAgentId
      ) {
        return;
      }
      setState(
        (s) => ({
          ...s,
          workspaceDirectoryOpenNonce: s.workspaceDirectoryOpenNonce + 1,
        }),
        false,
      );
    },


    openWorkspacePrimarySession(hostId: string, workspaceId: string, fallbackCwd?: string): void {
      const snap = getState();
      const detail = snap.hostDetails[hostId] ?? null;
      const sidebarConvs = snap.sidebarView?.projects
        .filter((p) => p.host_id === hostId)
        .flatMap((p) => p.conversations);
      const runningParentThreadKeys = buildRunningParentThreadKeys(
        snap.hostDetails,
        snap.archivedThreads,
        snap.stageRunningSubagentMeta,
      );
      const model = resolveWorkspaceDirectoryModel({
        hostId,
        workspaceId,
        hostDetail: detail,
        sidebarConversations: sidebarConvs,
        archivedThreads: snap.archivedThreads,
        threadCustomTitles: snap.threadCustomTitles,
        sidebarProjectSort: snap.sidebarProjectSort,
        threadManualOrder: snap.threadManualOrder,
        runningParentThreadKeys,
        workspacePanel: snap.workspacePanel,
        isDraftNewSession: snap.isDraftNewSession,
        selectedHostId: snap.selectedHostId,
        selectedAgentId: snap.selectedAgentId,
      });
      const wsKey = workspaceScopeKey(hostId, workspaceId);
      const targetId = resolveWorkspaceEntryAgentId(
        model.members,
        snap.lastSelectedAgentByWorkspace[wsKey],
      );
      if (targetId) {
        ctx.actions.selectAgent(hostId, targetId);
      } else {
        ctx.actions.startNewThreadDraft(
          hostId,
          fallbackCwd || model.workspace?.cwd || undefined,
          undefined,
          undefined,
          workspaceId,
        );
      }
    },


    stepWorkspaceSession(direction: -1 | 1): boolean {
      const snap = getState();
      if (
        snap.activeView !== "workspace" ||
        snap.workspacePanel !== "conversation" ||
        snap.isDraftNewSession ||
        !snap.selectedHostId ||
        !snap.selectedAgentId
      ) {
        return false;
      }
      const hostId = snap.selectedHostId;
      const detail = snap.hostDetails[hostId] ?? null;
      const activeAgent = detail?.agents.find((a) => a.agent_id === snap.selectedAgentId);
      if (!activeAgent || !activeAgent.workspace_id || activeAgent.parent_agent_id) {
        return false;
      }
      const sidebarConvs = snap.sidebarView?.projects
        .filter((p) => p.host_id === hostId)
        .flatMap((p) => p.conversations);
      const runningParentThreadKeys = buildRunningParentThreadKeys(
        snap.hostDetails,
        snap.archivedThreads,
        snap.stageRunningSubagentMeta,
      );
      const model = resolveWorkspaceDirectoryModel({
        hostId,
        workspaceId: activeAgent.workspace_id,
        hostDetail: detail,
        sidebarConversations: sidebarConvs,
        archivedThreads: snap.archivedThreads,
        threadCustomTitles: snap.threadCustomTitles,
        sidebarProjectSort: snap.sidebarProjectSort,
        threadManualOrder: snap.threadManualOrder,
        runningParentThreadKeys,
        workspacePanel: snap.workspacePanel,
        isDraftNewSession: snap.isDraftNewSession,
        selectedHostId: snap.selectedHostId,
        selectedAgentId: snap.selectedAgentId,
      });
      const target = resolveAdjacentWorkspaceMember(model.members, snap.selectedAgentId, direction);
      if (!target) return false;
      ctx.actions.selectAgent(hostId, target.agent.agent_id, null, direction > 0 ? "next" : "prev");
      return true;
    },


    updateViewportWidth(viewportWidth: number): void {
      const nextCompact = getState().isCompactViewport
        ? viewportWidth < COMPACT_VIEWPORT_EXPAND_PX
        : viewportWidth < COMPACT_VIEWPORT_COLLAPSE_PX;
      const nextTight = getState().isTightForDualSidebars
        ? viewportWidth < DUAL_SIDEBAR_RESTORE_PX
        : viewportWidth < DUAL_SIDEBAR_YIELD_PX;

      if (
        nextCompact === getState().isCompactViewport &&
        nextTight === getState().isTightForDualSidebars
      ) {
        return;
      }

      setState((s) => {
        let nextSidebarOpen = s.sidebarOpen;
        let nextYielded = s.sidebarAutoYieldedForSidePanel;
        let nextSidePanelOpen = s.sidePanelOpen;
        let nextCollapsedByResize = s.sidePanelCollapsedByResize;
        let nextUnseenTabIds = s.sidePanelUnseenTabIds;
        let nextTerminalFocused = s.terminalFocused;

        if (!s.isCompactViewport && nextCompact) {
          if (s.sidePanelOpen) {
            nextSidePanelOpen = false;
            nextCollapsedByResize = true;
            nextTerminalFocused = false;
          }
        } else if (s.isCompactViewport && !nextCompact) {
          const shouldRestoreSidePanel = s.sidePanelCollapsedByResize && !s.sidePanelUserDismissed;
          nextSidePanelOpen = s.sidePanelOpen || shouldRestoreSidePanel;
          nextCollapsedByResize = false;
          if (nextSidePanelOpen && !s.sidePanelOpen) {
            nextUnseenTabIds = EMPTY_SIDE_PANEL_UNSEEN_IDS;
          }
        }

        if (nextCompact) {
          nextSidebarOpen = false;
          nextYielded = false;
        } else if (s.isCompactViewport && !nextCompact) {
          nextSidebarOpen = nextTight && nextSidePanelOpen ? false : s.sidebarDesktopOpenPref;
          nextYielded = nextTight && nextSidePanelOpen && s.sidebarDesktopOpenPref;
        } else if (nextTight && nextSidePanelOpen && s.sidebarOpen) {
          nextSidebarOpen = false;
          nextYielded = true;
        } else if (!nextTight && s.sidebarAutoYieldedForSidePanel) {
          nextSidebarOpen = s.sidebarDesktopOpenPref;
          nextYielded = false;
        }

        return {
          ...s,
          isCompactViewport: nextCompact,
          isTightForDualSidebars: nextTight,
          sidebarOpen: nextSidebarOpen,
          sidebarAutoYieldedForSidePanel: nextYielded,
          sidePanelOpen: nextSidePanelOpen,
          sidePanelCollapsedByResize: nextCollapsedByResize,
          sidePanelUnseenTabIds: nextUnseenTabIds,
          terminalFocused: nextTerminalFocused,
        };
      });
    },


    setSidebarWidth(w: number, persist = true): void {
      const clamped = clampSidebarPrefWidth(w);
      setState((s) => (s.sidebarWidth === clamped ? s : { ...s, sidebarWidth: clamped }), persist);
    },


    resetSidebarWidth(): void {
      setState(
        (s) =>
          s.sidebarWidth === SIDEBAR_DEFAULT_WIDTH_PX
            ? s
            : { ...s, sidebarWidth: SIDEBAR_DEFAULT_WIDTH_PX },
        true,
      );
    },


    toggleProjectCollapsed(projectId: string): void {
      const nextCollapsed = !getState().collapsedProjectIds[projectId];
      setState(
        (s) => ({
          ...s,
          collapsedProjectIds: {
            ...s.collapsedProjectIds,
            [projectId]: nextCollapsed,
          },
        }),
        true,
      );
      void orbitIpc.updateUiPreferences({
        collapsed_project_ids: { [projectId]: nextCollapsed },
      });
    },


    setAllProjectsCollapsed(projectIds: string[], collapsed: boolean): void {
      if (projectIds.length === 0) return;
      const patchMap: Record<string, boolean> = {};
      for (const id of projectIds) {
        patchMap[id] = collapsed;
      }
      setState(
        (s) => {
          const next = { ...s.collapsedProjectIds };
          for (const id of projectIds) {
            next[id] = collapsed;
          }
          return {
            ...s,
            collapsedProjectIds: next,
          };
        },
        true,
      );
      void orbitIpc.updateUiPreferences({
        collapsed_project_ids: patchMap,
      });
    },


    async renameProject(project: SidebarProjectGroupView, nextName: string): Promise<void> {
      const cleanName = nextName.trim();
      if (!cleanName || cleanName === project.name) return;
      try {
        const directories =
          project.directories.length > 0 ? project.directories : [project.primary_cwd];
        await orbitIpc.upsertProject({
          projectId: project.pinned_project_id ?? undefined,
          hostId: project.host_id,
          name: cleanName,
          directories,
        });
        await ctx.actions.reloadFleetOnly();
        ctx.actions.refreshSidebarView();
        notifyToast(t("store.projectRenamed", { name: cleanName }));
      } catch (err) {
        notifyToast(t("store.failedRenameProject", { detail: String(err) }));
      }
    },


    async addProjectDirectory(hostId: string, dirPath: string, name?: string): Promise<void> {
      const cleanPath = dirPath.trim();
      if (!hostId || !cleanPath) return;
      try {
        const created = await orbitIpc.upsertProject({
          hostId,
          name: (name ?? basenameFromPath(cleanPath)) || cleanPath,
          directories: [cleanPath],
        });
        const keysToUnhide = new Set<string>([projectPathScopeKey(hostId, cleanPath)]);
        if (created.directories[0]) {
          keysToUnhide.add(projectPathScopeKey(hostId, created.directories[0]));
        }
        const hiddenFalsePatch: Record<string, boolean> = {};
        for (const k of keysToUnhide) {
          hiddenFalsePatch[k] = false;
        }
        setState(
          (s) => ({
            ...s,
            remoteFolderPickerHostId: null,
            hiddenProjectKeys: omitRecordKeys(s.hiddenProjectKeys, keysToUnhide),
            collapsedProjectIds: {
              ...s.collapsedProjectIds,
              [created.project_id]: false,
            },
          }),
          true,
        );
        void orbitIpc.updateUiPreferences({
          hidden_project_keys: hiddenFalsePatch,
          collapsed_project_ids: { [created.project_id]: false },
        });
        await ctx.actions.reloadFleetOnly();
        ctx.actions.startNewThreadDraft(hostId, created.directories[0] ?? cleanPath);
      } catch (err) {
        notifyToast(t("store.failedAddProject", { detail: String(err) }));
      }
    },


    async promptAddProject(preferredHostId?: string): Promise<void> {
      const targetHost =
        (preferredHostId
          ? getState().fleet.hosts.find((h) => h.host_id === preferredHostId)
          : undefined) ??
        getState().fleet.hosts.find((h) => h.host_id === getState().selectedHostId) ??
        getState().fleet.hosts[0];

      if (!targetHost) {
        ctx.actions.openSettings("hosts");
        return;
      }

      if (isLocalHostCard(targetHost)) {
        const initialDir =
          getState().selectedHostId === targetHost.host_id ? getState().selectedWorkspaceCwd : null;
        try {
          const picked = await orbitIpc.pickProjectFolder(initialDir);
          if (picked) {
            await ctx.actions.addProjectDirectory(targetHost.host_id, picked);
          }
        } catch (err) {
          notifyToast(`Could not open folder picker: ${String(err)}`);
        }
        return;
      }

      // Remote host (SSH / LAN / Relay): open click-to-navigate Remote Folder Browser
      const existingListing = getState().hostDetails[targetHost.host_id]?.directory_listing;
      setState((s) => ({ ...s, remoteFolderPickerHostId: targetHost.host_id }));
      void orbitIpc.listDirectory(
        targetHost.host_id,
        existingListing?.current_path ?? null,
      );
    },


    closeRemoteFolderPicker(): void {
      setState((s) => ({ ...s, remoteFolderPickerHostId: null }));
    },


    async deleteProject(project: SidebarProjectGroupView): Promise<void> {
      const hostId = project.host_id;
      try {
        const hostDetail = getState().hostDetails[hostId];
        const projectWsIdSet = new Set<string>(project.workspace_ids ?? []);
        for (const ws of project.workspaces ?? []) {
          if (ws.workspace_id) projectWsIdSet.add(ws.workspace_id);
        }

        // Collect all primary conversations belonging to this project (including any hidden
        // from `project.conversations` when `active_unread` or search filtering is active).
        const targetAgentsById = new Map<string, SidebarProjectGroupView["conversations"][number]["agent"]>();
        for (const { agent } of project.conversations) {
          targetAgentsById.set(agent.agent_id, agent);
        }
        for (const ag of hostDetail?.agents ?? []) {
          if (ag.background || isHiddenFromSidebarCard(ag)) continue;
          if (
            (ag.workspace_id && projectWsIdSet.has(ag.workspace_id)) ||
            matchesProjectDirectory(project.directories, ag.cwd)
          ) {
            targetAgentsById.set(ag.agent_id, ag);
          }
        }
        const targetAgents = Array.from(targetAgentsById.values());

        const running = targetAgents.filter(
          (agent) =>
            isAgentForegroundRunning(agent) ||
            isAgentBackgroundWaiting(agent) ||
            agent.is_awaiting_permission,
        );
        if (running.length > 0) {
          await Promise.allSettled(
            running.map((agent) => orbitIpc.interruptAgent(hostId, agent.agent_id)),
          );
        }

        if (targetAgents.length > 0) {
          await Promise.allSettled(
            targetAgents.map((agent) => orbitIpc.deleteAgent(hostId, agent.agent_id)),
          );
        }

        // Archive unarchived curated Mission Workspaces belonging to this project so empty
        // curated workspace groups never recreate the deleted project in the sidebar.
        const curatedWsIds = new Set<string>();
        for (const ws of project.workspaces ?? []) {
          if (ws.is_curated !== false && ws.workspace_id) {
            curatedWsIds.add(ws.workspace_id);
          }
        }
        for (const ws of hostDetail?.workspaces ?? []) {
          if (!ws.is_curated || ws.archived_at || ws.background) continue;
          const root = ws.project_root || ws.source_cwd || ws.cwd;
          if (
            projectWsIdSet.has(ws.workspace_id) ||
            matchesProjectDirectory(project.directories, root)
          ) {
            curatedWsIds.add(ws.workspace_id);
          }
        }
        if (curatedWsIds.size > 0) {
          await Promise.allSettled(
            Array.from(curatedWsIds).map((wsId) =>
              orbitIpc.archiveWorkspace(hostId, wsId, false),
            ),
          );
        }

        const removedPinnedIds = new Set<string>();
        if (project.pinned_project_id) {
          removedPinnedIds.add(project.pinned_project_id);
        }
        for (const pinned of getState().fleet.projects ?? []) {
          if (
            pinned.host_id === hostId &&
            pinned.directories.some((dir) => matchesProjectDirectory(project.directories, dir))
          ) {
            removedPinnedIds.add(pinned.project_id);
          }
        }
        if (removedPinnedIds.size > 0) {
          await Promise.all(
            Array.from(removedPinnedIds).map((pid) => orbitIpc.removeProject(pid)),
          );
        }

        const deletedAgentIds = new Set(targetAgents.map((a) => a.agent_id));
        const deletedThreadKeys = new Set(
          targetAgents.map((a) => threadScopeKey(hostId, a.agent_id)),
        );

        setState((s) => {
          const nextHidden = { ...s.hiddenProjectKeys };
          nextHidden[projectPathScopeKey(hostId, project.primary_cwd)] = true;
          for (const dir of project.directories) {
            nextHidden[projectPathScopeKey(hostId, dir)] = true;
          }

          const nextCollapsed = { ...s.collapsedProjectIds };
          delete nextCollapsed[project.id];
          for (const pid of removedPinnedIds) {
            delete nextCollapsed[pid];
          }

          const wasSelectedAgent =
            !s.isDraftNewSession &&
            s.selectedHostId === hostId &&
            s.selectedAgentId !== null &&
            deletedAgentIds.has(s.selectedAgentId);
          const wasSelectedProjectCwd =
            s.selectedHostId === hostId &&
            matchesProjectDirectory(project.directories, s.selectedWorkspaceCwd);

          let nextHostId = s.selectedHostId;
          let nextAgentId = s.selectedAgentId;
          let nextCwd = s.selectedWorkspaceCwd;
          let nextDraft = s.isDraftNewSession;

          if (wasSelectedAgent || wasSelectedProjectCwd) {
            const nextProject =
              (s.sidebarView?.projects ?? []).find(
                (p) =>
                  p.id !== project.id &&
                  !nextHidden[projectPathScopeKey(p.host_id, p.primary_cwd)] &&
                  !(
                    p.host_id === hostId &&
                    matchesProjectDirectory(project.directories, p.primary_cwd)
                  ),
              ) ?? null;

            if (nextProject) {
              nextHostId = nextProject.host_id;
              nextCwd = nextProject.primary_cwd;
              nextAgentId = null;
              nextDraft = true;
            } else {
              nextAgentId = null;
              nextCwd = "~";
              nextDraft = true;
            }
          }

          let scoped = dropSidePanelScopes(
            s,
            deletedThreadKeys,
            targetAgents.map((a) => ({ hostId, agentId: a.agent_id })),
          );
          if (wasSelectedAgent || wasSelectedProjectCwd) {
            const nextScopeKey = resolveSidePanelScopeKey({
              selectedHostId: nextHostId,
              selectedAgentId: nextAgentId,
              isDraftNewSession: nextDraft,
              hostDetails: s.hostDetails,
              archivedThreads: s.archivedThreads,
            });
            scoped = switchSidePanelScope(scoped, nextScopeKey, {
              dropCurrent: wasSelectedAgent || (nextDraft && (!nextCwd || nextCwd === "~")),
            });
            if (nextDraft && nextCwd) {
              scoped = rebindDraftSidePanelCwd(
                { ...scoped, isDraftNewSession: true },
                nextCwd,
              );
            }
          }

          return {
            ...scoped,
            selectedHostId: nextHostId,
            selectedAgentId: nextAgentId,
            selectedWorkspaceCwd: nextCwd,
            selectedDiffPath:
              wasSelectedAgent || wasSelectedProjectCwd ? null : s.selectedDiffPath,
            isDraftNewSession: nextDraft,
            hiddenProjectKeys: nextHidden,
            collapsedProjectIds: nextCollapsed,
            ...purgeThreadScopeMaps(s, deletedThreadKeys),
          };
        }, true);
        draftPersistence.removeScopes(deletedThreadKeys, true);
        ctx.pruneStageKeyAccess(deletedThreadKeys);

        const hiddenTruePatch: Record<string, boolean> = {
          [projectPathScopeKey(hostId, project.primary_cwd)]: true,
        };
        for (const dir of project.directories) {
          hiddenTruePatch[projectPathScopeKey(hostId, dir)] = true;
        }
        void orbitIpc.updateUiPreferences({
          hidden_project_keys: hiddenTruePatch,
          collapsed_project_ids: { [project.id]: false },
        });
        await ctx.actions.reloadFleetOnly();
        await ctx.actions.reloadHostDetail(hostId, false);
        ctx.actions.refreshSidebarView();
        notifyToast(t("store.projectDeleted"));
      } catch (err) {
        notifyToast(t("store.failedDeleteProject", { detail: String(err) }));
        throw err;
      }
    },


    // =========================================================================
    // Git Repo Inspection, Project Reordering & Mission Workspace Actions
    // =========================================================================

    async inspectGitRepos(
      hostId: string,
      path: string,
      extraDirs?: string[],
    ): Promise<GitReposInspectionView | null> {
      if (!hostId || !path || path === "~") return null;
      try {
        const res = await orbitIpc.inspectGitRepos(hostId, path, extraDirs);
        const cacheKey = `${hostId}::${path}`;
        gitReposDirectWriteSeq += 1;
        gitReposDirectWriteSeqByKey.set(cacheKey, gitReposDirectWriteSeq);
        setState((s) => {
          const capped = capGitReposCache(
            {
              ...s.gitReposCache,
              [cacheKey]: res,
            },
            {
              selectedHostId: s.selectedHostId,
              selectedWorkspaceCwd: s.selectedWorkspaceCwd,
              sidePanelTabs: s.sidePanelTabs,
            },
            cacheKey,
          );
          pruneDirectGitRepoSeqs(capped);
          return {
            ...s,
            gitReposCache: capped,
          };
        });
        ctx.actions.refreshSidebarView();
        return res;
      } catch {
        return null;
      }
    },


    async reorderProjects(orderedKeys: string[]): Promise<void> {
      const prevSort = getState().sidebarProjectSort;
      const prevSidebarView = getState().sidebarView;
      if (prevSidebarView && orderedKeys.length > 0) {
        const rank = new Map<string, number>();
        orderedKeys.forEach((k, idx) => rank.set(k, idx));
        const projectKey = (p: (typeof prevSidebarView.projects)[number]) =>
          p.sort_order_key || p.pinned_project_id || projectPathScopeKey(p.host_id, p.primary_cwd);
        const optimisticProjects = [...prevSidebarView.projects].sort((a, b) => {
          const ra = rank.get(projectKey(a)) ?? Number.MAX_SAFE_INTEGER;
          const rb = rank.get(projectKey(b)) ?? Number.MAX_SAFE_INTEGER;
          return ra - rb;
        });
        setState(
          (s) => ({
            ...s,
            sidebarProjectSort: "manual",
            sidebarView: s.sidebarView
              ? { ...s.sidebarView, projects: optimisticProjects }
              : s.sidebarView,
          }),
          true,
        );
      }
      try {
        await orbitIpc.reorderProjects(orderedKeys);
        void orbitIpc.updateUiPreferences({ sidebar_sort_mode: "manual" });
        if (prevSort !== "manual") {
          notifyToast(t("sidebar.switchedToCustomOrder"));
        }
        ctx.actions.refreshSidebarView();
      } catch (err) {
        setState(
          (s) => ({
            ...s,
            sidebarProjectSort: prevSort,
            sidebarView: prevSidebarView ?? s.sidebarView,
          }),
          false,
        );
        notifyToast(t("store.failedReorderProjects", { detail: String(err) }));
      }
    },


    toggleWorkspaceCollapsed(workspaceId: string): void {
      const isCurrentlyCollapsed = getState().collapsedWorkspaceIds[workspaceId] !== false;
      const nextCollapsed = !isCurrentlyCollapsed;
      setState(
        (s) => ({
          ...s,
          collapsedWorkspaceIds: {
            ...s.collapsedWorkspaceIds,
            [workspaceId]: nextCollapsed,
          },
        }),
        true,
      );
      void orbitIpc.updateUiPreferences({
        collapsed_workspace_ids: { [workspaceId]: nextCollapsed },
      });
    },


    archiveSubagent(
      hostId: string,
      parentAgentId: string,
      target: {
        id: string;
        providerSubagentId?: string | null;
        childAgentId?: string | null;
        role?: string;
      },
    ): void {
      archiveSubagentTargets(hostId, parentAgentId, [target]);
      if (!target.childAgentId) {
        notifyToast(
          target.role
            ? t("store.archivedNamedSubagent", { role: target.role })
            : t("store.archivedSubagent"),
        );
      }
    },

    archiveFinishedSubagents(
      hostId: string,
      parentAgentId: string,
      targets: Array<{
        id: string;
        providerSubagentId?: string | null;
        childAgentId?: string | null;
      }>,
    ): void {
      if (targets.length === 0) return;
      archiveSubagentTargets(hostId, parentAgentId, targets);
      notifyToast(t("store.archivedFinishedSubagents", { count: targets.length }));
    },
  };
}
