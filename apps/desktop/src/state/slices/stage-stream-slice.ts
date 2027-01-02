import { type ComposerInlineDirective, resolveComposerSubmission } from "@/lib/slash-commands";
import {
  createSideQuestionThreadKey,
  formatSideQuestionTabTitle,
  sideQuestionStateScopeKey,
} from "../side-panel-scope";
import {
  PROVIDERS,
  modeLabel,
} from "@/components/composer/composer-constants";
import { t as translateGlobal } from "@/lib/i18n";
import {
  hasNonEmptyScopeDraft,
} from "@/lib/draft-persistence";
import {
  buildFolderTreeSummary,
  expandClaudeCommandArguments,
  isValidHttpsReferenceUrl,
  removeInlineMentionFromDraft,
} from "@/lib/inline-mentions";
import {
  defaultMimeForMedia,
  detectRichMediaKind,
  estimatePdfPageCount,
} from "@/lib/media-utils";
import {
  getCachedPromptImage,
  recordRecentSentTurnImages,
  seedPromptImagePreview,
  type SentImagePreviewMeta,
} from "@/lib/prompt-image-cache";
import {
  getCatalogForProvider,
  modelSupportsFastMode,
  resolveActiveModelSpec,
  resolveSupportedEffortForModel,
} from "@/lib/model-catalog";
import {
  dispatchOpenComposerModelPicker,
  dispatchOpenStageRewindDialog,
  dispatchSlashCommandDialog,
} from "@/lib/slash-dialog-events";
import {
  projectAccountSlotKey,
  resolveEffectiveDraftAccount,
  resolveProjectAccountSlotId,
} from "@/lib/accounts";
import {
  matchesProjectDirectory,
} from "@/lib/projects";
import { isPersonalAgentCard } from "../selectors/personal-agent-selectors";
import {
  COMPOSER_DRAFT_NEW_SESSION_SCOPE,
  type ComposerContextInput,
  type ComposerDraftConfig,
  type ComposerDraftState,
  type PromptBadge,
  type ProviderKind,
  type ReasoningEffort,
  type SessionMode,
  type SlashCommandInvocation,
  type SlashDirective,
  type StageTurnView,
  type TimelineItemView,
  orbitIpc,
  resolvePromptDispatchMode,
} from "@/lib/orbit-ipc";
import {
  INITIAL_STAGE_TURN_WINDOW,
  OLDER_STAGE_TURN_PAGE_SIZE,
  computeEarlierTurnSliceRequest,
  mergePrependedStageTurns,
  mergeStageDeltaWithWindow,
} from "@/lib/stage-pagination";
import {
  containsInlineMentionToken,
  extractLineSnippet,
} from "@/lib/symbol-mentions";
import {
  type InlineAiEditPromptParams,
  buildInlineAiEditPrompt,
} from "@/lib/codemirror-helpers";
import {
  MAX_ATTACHMENT_BYTES,
  MAX_WORKSPACE_FILES_CACHE_ENTRIES,
  basenameFromPath,
  capRecordEntries,
  composerScopeKey,
  isLikelyTextFile,
  isOfflineUploadError,
  prependUniqueBy,
  resolveAvailableDraftProvider,
  slugifyPrefixedBranch,
  syncStageRunningSubagentMeta,
} from "../store-helpers";
import { selectActiveGoalForAgent } from "../selectors/session-selectors";
import type { OrbitStoreContext } from "../store-runtime";
import type {
  ContextMentionItem,
  DiffQuoteSnippet,
  InlineMentionTarget,
  MediaPreviewTarget,
  PastedAttachment,
  PendingDraftCreateState,
  QueuedPromptItem,
  WindowedAgentStageView,
} from "../store-types";

function collectSettledFileMutatingStepKeys(
  turn: StageTurnView | undefined,
): Set<string> {
  const keys = new Set<string>();
  if (!turn) return keys;
  const visitItem = (item: TimelineItemView) => {
    if (item.item_type !== "tool_call") return;
    if (item.status !== "completed" && item.status !== "failed") return;
    const kind = item.detail.kind;
    if (kind === "file_edit" || kind === "shell") {
      keys.add(`${item.call_id}:${item.seq}`);
    }
  };
  for (const item of turn.folded_steps) visitItem(item);
  for (const seg of turn.live_segments) {
    if (seg.kind === "step_group") {
      for (const item of seg.items) visitItem(item);
    }
  }
  return keys;
}

function deltaHasSettledFileMutatingStep(
  prevTurns: readonly StageTurnView[] | undefined,
  changedTurns: readonly StageTurnView[],
): boolean {
  if (changedTurns.length === 0) return false;
  const prevByKey = new Map<string, StageTurnView>();
  if (prevTurns) {
    for (const t of prevTurns) prevByKey.set(t.key, t);
  }
  for (const nextTurn of changedTurns) {
    const prevTurn = prevByKey.get(nextTurn.key);
    if (nextTurn.turn_diffs.length > (prevTurn?.turn_diffs.length ?? 0)) {
      return true;
    }
    const nextMutating = collectSettledFileMutatingStepKeys(nextTurn);
    if (nextMutating.size === 0) continue;
    const prevMutating = collectSettledFileMutatingStepKeys(prevTurn);
    for (const k of nextMutating) {
      if (!prevMutating.has(k)) return true;
    }
  }
  return false;
}

export function createStageStreamSlice(ctx: OrbitStoreContext) {
  const {
    applyStageCacheUpdate,
    draftPersistence,
    emitComposerDraftChange,
    emitDraftPresenceChange,
    flushPendingSeenMarks,
    getState,
    markThreadSeenInCore,
    notifyToast,
    setState,
    stagePullGates,
    terminalChannels,
  } = ctx;

  const inflightAttachmentUploads = new Map<string, Promise<void>>();
  const inFlightWorkspaceFiles = new Map<string, { promise: Promise<void>; force: boolean }>();
  const lastWorkspaceFilesFetchedAt = new Map<string, number>();
  const submittingComposerScopes = new Set<string>();
  const earlierStageLoads = new Map<string, Promise<number>>();
  const inflightQueueOps = new Set<string>();
  const localQueuedDraftExtras = new Map<
    string,
    Pick<QueuedPromptItem, "slashDirective" | "contexts" | "pastes" | "quotes">
  >();

  interface ComposerDraftSnapshot {
    draft: string;
    slashDirective: ComposerInlineDirective | null;
    inlineMentions: InlineMentionTarget[];
    contextItems: ContextMentionItem[];
    pastedAttachments: PastedAttachment[];
    diffQuotes: DiffQuoteSnippet[];
  }

  function formatSubmitErrorToast(err: unknown): string {
    const detail = err instanceof Error ? err.message : String(err);
    const trimmed = detail.trim();
    const base = translateGlobal("common.actionFailed");
    return trimmed ? `${base} (${trimmed})` : base;
  }

  function captureComposerDraftSnapshot(scopeKey: string): ComposerDraftSnapshot {
    const cur = getState();
    return {
      draft: cur.composerDrafts[scopeKey] ?? "",
      slashDirective: cur.slashDirectives[scopeKey] ?? null,
      inlineMentions: [...(cur.inlineMentions[scopeKey] ?? [])],
      contextItems: [...(cur.contextItems[scopeKey] ?? [])],
      pastedAttachments: [...(cur.pastedAttachments[scopeKey] ?? [])],
      diffQuotes: [...(cur.diffQuotes[scopeKey] ?? [])],
    };
  }

  function mergeRestoredDraftText(snapshotDraft: string, currentDraft: string): string {
    if (currentDraft.trim().length > 0 && snapshotDraft.trim().length > 0) {
      return `${snapshotDraft}\n\n${currentDraft}`;
    }
    if (snapshotDraft.trim().length > 0) {
      return snapshotDraft;
    }
    return currentDraft || snapshotDraft;
  }

  function publishComposerDraftForScope(
    scopeKey: string,
    text: string,
    immediate: boolean = true,
  ): void {
    const cleanScope = scopeKey.trim();
    if (!cleanScope) return;
    const snap = getState();
    if (cleanScope.startsWith("draft::")) {
      const hostId = cleanScope.slice("draft::".length).trim();
      if (!hostId) return;
      const draftConfig: ComposerDraftConfig = {
        provider: snap.draftProvider,
        acp_agent_id: snap.draftAcpAgentId ?? null,
        model: snap.draftModels[snap.draftProvider] ?? null,
        effort: snap.draftEffort,
        fast_mode: snap.draftFastMode,
        mode: snap.draftMode,
      };
      void orbitIpc.syncComposerDraft(
        hostId,
        COMPOSER_DRAFT_NEW_SESSION_SCOPE,
        text,
        draftConfig,
        immediate,
      );
      return;
    }
    const sepIdx = cleanScope.indexOf("::");
    if (sepIdx <= 0) return;
    const hostId = cleanScope.slice(0, sepIdx).trim();
    const agentId = cleanScope.slice(sepIdx + 2).trim();
    if (!hostId || !agentId || agentId.startsWith("opt_")) return;
    void orbitIpc.syncComposerDraft(hostId, agentId, text, null, immediate);
  }

  function clearScopeDraft(scopeKey: string, clearDirective = false): void {
    setState((s) => ({
      ...s,
      composerDrafts: { ...s.composerDrafts, [scopeKey]: "" },
      ...(clearDirective ? { slashDirectives: { ...s.slashDirectives, [scopeKey]: null } } : {}),
    }));
    draftPersistence.flushNow();
    publishComposerDraftForScope(scopeKey, "", true);
  }

  function stripPendingPreviewUrls(
    contexts: readonly ContextMentionItem[],
    pendingRevokeUrls: ReadonlySet<string>,
  ): ContextMentionItem[] {
    return contexts.map((ctx) => {
      if (ctx.kind === "file" && ctx.previewUrl && pendingRevokeUrls.has(ctx.previewUrl)) {
        return { ...ctx, previewUrl: undefined };
      }
      if (ctx.kind === "image" && ctx.previewUrl && pendingRevokeUrls.has(ctx.previewUrl)) {
        return { ...ctx, previewUrl: "" };
      }
      return ctx;
    });
  }

  function restoreComposerDraftSnapshot(
    scopeKey: string,
    snapshot: ComposerDraftSnapshot,
  ): void {
    let restoredText = "";
    setState((s) => {
      const mergedDraft = mergeRestoredDraftText(snapshot.draft, s.composerDrafts[scopeKey] ?? "");
      restoredText = mergedDraft;
      return {
        ...s,
        composerDrafts: { ...s.composerDrafts, [scopeKey]: mergedDraft },
        slashDirectives: {
          ...s.slashDirectives,
          [scopeKey]: s.slashDirectives[scopeKey] ?? snapshot.slashDirective,
        },
        inlineMentions: {
          ...s.inlineMentions,
          [scopeKey]: prependUniqueBy(
            snapshot.inlineMentions,
            s.inlineMentions[scopeKey] ?? [],
            (m) => m.token,
          ),
        },
        contextItems: {
          ...s.contextItems,
          [scopeKey]: prependUniqueBy(
            snapshot.contextItems,
            s.contextItems[scopeKey] ?? [],
            (c) => c.id,
          ),
        },
        pastedAttachments: {
          ...s.pastedAttachments,
          [scopeKey]: prependUniqueBy(
            snapshot.pastedAttachments,
            s.pastedAttachments[scopeKey] ?? [],
            (p) => p.id,
          ),
        },
        diffQuotes: {
          ...s.diffQuotes,
          [scopeKey]: prependUniqueBy(
            snapshot.diffQuotes,
            s.diffQuotes[scopeKey] ?? [],
            (q) => q.id,
          ),
        },
      };
    });
    draftPersistence.flushNow();
    publishComposerDraftForScope(scopeKey, restoredText, true);
  }

  function rememberLocalQueuedDraftExtras(
    queueId: string,
    extras: Pick<QueuedPromptItem, "slashDirective" | "contexts" | "pastes" | "quotes">,
  ): void {
    localQueuedDraftExtras.set(queueId, extras);
    if (localQueuedDraftExtras.size > 32) {
      const oldest = localQueuedDraftExtras.keys().next().value;
      if (oldest) localQueuedDraftExtras.delete(oldest);
    }
  }

  function updateContextMentionItem(
    scopeKey: string,
    id: string,
    updater: (item: ContextMentionItem) => ContextMentionItem,
  ): void {
    setState((s) => ({
      ...s,
      contextItems: {
        ...s.contextItems,
        [scopeKey]: (s.contextItems[scopeKey] ?? []).map((item) =>
          item.id === id ? updater(item) : item,
        ),
      },
    }));
  }

  function removeContextMentionInScope(scopeKey: string, id: string): void {
    const removed = (getState().contextItems[scopeKey] ?? []).find((c) => c.id === id);
    if (
      removed &&
      (removed.kind === "image" || removed.kind === "file") &&
      removed.previewUrl?.startsWith("blob:")
    ) {
      URL.revokeObjectURL(removed.previewUrl);
    }
    setState((s) => ({
      ...s,
      contextItems: {
        ...s.contextItems,
        [scopeKey]: (s.contextItems[scopeKey] ?? []).filter((c) => c.id !== id),
      },
      mediaPreviewTarget:
        removed &&
        (removed.kind === "image" || removed.kind === "file") &&
        removed.previewUrl &&
        s.mediaPreviewTarget?.localUrl === removed.previewUrl
          ? null
          : s.mediaPreviewTarget,
    }));
  }

  async function uploadContextAttachmentToHost(
    scopeKey: string,
    itemId: string,
    file: File,
    filename: string,
    hostId: string,
    throwOnError: boolean,
  ): Promise<void> {
    updateContextMentionItem(scopeKey, itemId, (cur) =>
      cur.kind === "image" || cur.kind === "file" ? { ...cur, uploading: true } : cur,
    );

    const task = (async () => {
      try {
        const buf = await file.arrayBuffer();
        const staged = await orbitIpc.stageHostAttachmentBytes(
          hostId,
          filename,
          new Uint8Array(buf),
        );
        updateContextMentionItem(scopeKey, itemId, (cur) => {
          if (cur.kind === "image") {
            return {
              ...cur,
              filename: staged.filename,
              path: staged.path,
              sizeBytes: staged.size_bytes,
              stagedHostId: hostId,
              uploading: false,
            };
          }
          if (cur.kind === "file") {
            return {
              ...cur,
              path: staged.path,
              filename: staged.filename,
              sizeBytes: staged.size_bytes,
              stagedHostId: hostId,
              uploading: false,
            };
          }
          return cur;
        });
      } catch (err) {
        const msg = String(err);
        updateContextMentionItem(scopeKey, itemId, (cur) =>
          cur.kind === "image" || cur.kind === "file" ? { ...cur, uploading: false } : cur,
        );
        if (throwOnError) {
          throw err;
        }
        if (isOfflineUploadError(msg)) {
          notifyToast(translateGlobal("composer.toastHostOfflineUpload"));
        } else {
          removeContextMentionInScope(scopeKey, itemId);
          notifyToast(translateGlobal("composer.toastUploadFailed", { error: msg }));
        }
      } finally {
        inflightAttachmentUploads.delete(itemId);
      }
    })();

    inflightAttachmentUploads.set(itemId, task);
    await task;
  }

  async function tryPullStagePrepend(
    tlKey: string,
    hostId: string,
    agentId: string,
    existing: WindowedAgentStageView,
  ): Promise<boolean> {
    const prevTurns = existing.turns;
    const delta = await orbitIpc.getAgentStagePrependDelta({
      host_id: hostId,
      agent_id: agentId,
      since_revision: existing.revision,
      since_aux_revision: existing.aux_revision ?? null,
      known_first_turn_key: prevTurns[0]?.key ?? "",
      known_second_turn_key: prevTurns[1]?.key ?? "",
      known_tail_turn_key: prevTurns[prevTurns.length - 1]?.key ?? "",
      known_turn_count: prevTurns.length,
      known_latest_seq: existing.latest_seq || null,
      omit_session_diffs: true,
    }).catch(() => null);
    if (!delta || delta.fallback_full || delta.revision < existing.revision) return false;

    setState((s) => {
      const cur = s.stages[tlKey];
      if (cur !== existing) return s;
      const hasTurnChanges = delta.prepended_turns.length > 0 || delta.tail_changed_turns.length > 0;
      if (!hasTurnChanges && delta.aux_unchanged && cur.revision === delta.revision &&
          cur.latest_seq === delta.latest_seq && cur.has_older_history === delta.has_older_history &&
          cur.oldest_loaded_seq === delta.oldest_loaded_seq) return s;

      let turns = cur.turns;
      if (hasTurnChanges) {
        const tailFrom = delta.tail_changed_turns.length > 0
          ? delta.tail_replace_from_turn_index
          : delta.total_turn_count;
        const retainedCount = Math.max(0, tailFrom - delta.prepended_turns.length);
        const start = delta.replace_head_count;
        const retained = cur.turns.slice(start, start + retainedCount).map((turn, index) => {
          const turnIndex = delta.prepended_turns.length + index;
          return turn.turn_index === turnIndex ? turn : { ...turn, turn_index: turnIndex };
        });
        turns = [...delta.prepended_turns, ...retained, ...delta.tail_changed_turns];
      }
      const auxUnchanged = delta.aux_unchanged;
      const nextStage: WindowedAgentStageView = {
        ...cur,
        revision: delta.revision,
        agent: delta.agent ?? cur.agent,
        turns,
        pending_permissions: auxUnchanged ? cur.pending_permissions : delta.pending_permissions,
        pending_questions: auxUnchanged ? cur.pending_questions : delta.pending_questions,
        pending_plan_approval: auxUnchanged ? cur.pending_plan_approval : (delta.pending_plan_approval ?? null),
        session_turn_diffs: cur.session_turn_diffs,
        insights: auxUnchanged ? cur.insights : delta.insights,
        latest_seq: Math.max(delta.latest_seq, cur.latest_seq),
        aux_revision: delta.aux_revision,
        window_start_turn_index: delta.window_start_turn_index,
        total_turn_count: delta.total_turn_count,
        has_older_turns: delta.has_older_turns,
        has_older_history: delta.has_older_history,
        oldest_loaded_seq: delta.oldest_loaded_seq || cur.oldest_loaded_seq,
        active_turn_key: delta.active_turn_key,
      };
      const stages = applyStageCacheUpdate(s, tlKey, nextStage);
      return {
        ...s,
        stages,
        stageRunningSubagentMeta: syncStageRunningSubagentMeta(
          s.stageRunningSubagentMeta, stages, tlKey, nextStage, auxUnchanged,
        ),
      };
    });
    return true;
  }

  return {

    async pullStageDelta(hostId: string, agentId: string, forceFull = false): Promise<void> {
      const tlKey = `${hostId}::${agentId}`;
      let gate = stagePullGates.get(tlKey);
      if (!gate) {
        gate = { inFlight: false, queued: false, forceFull: false };
        stagePullGates.set(tlKey, gate);
      }
      if (gate.inFlight) {
        gate.queued = true;
        gate.forceFull = gate.forceFull || forceFull;
        return;
      }

      gate.inFlight = true;
      let nextForceFull = forceFull;

      try {
        while (true) {
          gate.queued = false;
          gate.forceFull = false;

          const existing = getState().stages[tlKey];
          if (!nextForceFull && earlierStageLoads.has(tlKey) && existing && existing.revision > 0 &&
              (existing.window_start_turn_index ?? 0) === 0 && existing.turns.length > 0 &&
              await tryPullStagePrepend(tlKey, hostId, agentId, existing)) {
            if (!gate.queued) break;
            nextForceFull = gate.forceFull;
            continue;
          }
          const sinceRevision = nextForceFull || !existing ? 0 : existing.revision;
          const sinceAuxRevision =
            nextForceFull || !existing ? null : (existing.aux_revision ?? null);
          const delta = await orbitIpc.getAgentStageDelta(
            hostId,
            agentId,
            sinceRevision,
            sinceAuxRevision,
            sinceRevision === 0 ? INITIAL_STAGE_TURN_WINDOW : null,
          );

          const prevAgent = existing?.agent ?? null;
          const nextAgent = delta.agent;
          const agentChanged =
            nextAgent !== null &&
            (prevAgent === null ||
              prevAgent.status_label !== nextAgent.status_label ||
              prevAgent.latest_seq !== nextAgent.latest_seq ||
              prevAgent.is_running !== nextAgent.is_running ||
              Boolean(prevAgent.has_background_tasks) !== Boolean(nextAgent.has_background_tasks) ||
              Boolean(prevAgent.has_armed_timers) !== Boolean(nextAgent.has_armed_timers) ||
              Boolean(prevAgent.has_running_subagents) !== Boolean(nextAgent.has_running_subagents) ||
              Boolean(prevAgent.has_pending_async_work) !== Boolean(nextAgent.has_pending_async_work) ||
              prevAgent.is_awaiting_permission !== nextAgent.is_awaiting_permission ||
              (prevAgent.queued_prompts?.length ?? 0) !== (nextAgent.queued_prompts?.length ?? 0) ||
              (prevAgent.queued_prompts ?? []).some(
                (q, i) => q.queue_id !== nextAgent.queued_prompts?.[i]?.queue_id,
              ) ||
              prevAgent.model !== nextAgent.model ||
              prevAgent.effort !== nextAgent.effort ||
              prevAgent.title !== nextAgent.title ||
              prevAgent.cwd !== nextAgent.cwd ||
              prevAgent.updated_at_rfc3339 !== nextAgent.updated_at_rfc3339 ||
              JSON.stringify(prevAgent.mode) !== JSON.stringify(nextAgent.mode));

          const isReset = delta.reset || sinceRevision === 0 || !existing;
          const auxChanged =
            !delta.aux_unchanged &&
            (delta.aux_revision ?? 0) !== (existing?.aux_revision ?? -1);
          const olderStateChanged =
            Boolean(delta.has_older_history) !== Boolean(existing?.has_older_history) ||
            (delta.oldest_loaded_seq ?? 0) !== (existing?.oldest_loaded_seq ?? 0);
          const hasChanges =
            isReset ||
            delta.revision !== existing.revision ||
            delta.changed_turns.length > 0 ||
            agentChanged ||
            auxChanged ||
            olderStateChanged;

          if (hasChanges) {
            let latestSeqToMark: number | null = null;
            let needsFullRetry = false;
            setState((s) => {
              const prev = s.stages[tlKey];
              if (sinceRevision > 0 && !prev && !delta.reset) {
                needsFullRetry = true;
                return s;
              }
              const resetTurns = delta.reset || sinceRevision === 0 || !prev;
              const mergedWindow = mergeStageDeltaWithWindow(prev, delta, sinceRevision);
              const reusePrevAux = Boolean(delta.aux_unchanged && !resetTurns && prev);
              const mergedStage: WindowedAgentStageView = {
                revision: delta.revision,
                host_id: delta.host_id,
                agent: delta.agent ?? prev?.agent ?? null,
                turns: mergedWindow.turns,
                window_start_turn_index: mergedWindow.window_start_turn_index,
                total_turn_count: mergedWindow.total_turn_count,
                has_older_turns:
                  mergedWindow.window_start_turn_index > 0 || Boolean(delta.has_older_history),
                has_older_history: Boolean(delta.has_older_history),
                oldest_loaded_seq: delta.oldest_loaded_seq ?? prev?.oldest_loaded_seq ?? 0,
                pending_permissions: reusePrevAux
                  ? prev.pending_permissions
                  : delta.pending_permissions,
                pending_questions: reusePrevAux
                  ? prev.pending_questions
                  : delta.pending_questions,
                pending_plan_approval: reusePrevAux
                  ? (prev.pending_plan_approval ?? null)
                  : (delta.pending_plan_approval ?? null),
                session_turn_diffs: reusePrevAux
                  ? prev.session_turn_diffs
                  : delta.session_turn_diffs,
                insights: reusePrevAux ? prev.insights : delta.insights,
                latest_seq: delta.latest_seq,
                aux_revision: delta.aux_revision ?? prev?.aux_revision ?? 0,
              };
              const isViewing =
                s.workspacePanel === "conversation" &&
                !s.isDraftNewSession &&
                s.selectedHostId === hostId &&
                s.selectedAgentId === agentId;
              if (isViewing) {
                latestSeqToMark = Math.max(mergedStage.latest_seq, mergedStage.agent?.latest_seq ?? 0);
              }
              const nextStages = applyStageCacheUpdate(s, tlKey, mergedStage);
              const nextRunningMeta = syncStageRunningSubagentMeta(
                s.stageRunningSubagentMeta,
                nextStages,
                tlKey,
                mergedStage,
                reusePrevAux,
              );
              return {
                ...s,
                stages: nextStages,
                stageRunningSubagentMeta: nextRunningMeta,
              };
            });
            if (needsFullRetry) {
              gate.queued = true;
              gate.forceFull = true;
            }
            if (latestSeqToMark !== null) {
              markThreadSeenInCore(hostId, agentId, latestSeqToMark);
            }
            if (
              !isReset &&
              delta.changed_turns.length > 0 &&
              deltaHasSettledFileMutatingStep(existing?.turns, delta.changed_turns)
            ) {
              const postSnap = getState();
              if (
                !postSnap.isDraftNewSession &&
                postSnap.selectedHostId === hostId &&
                postSnap.selectedAgentId === agentId
              ) {
                const targetCwd = delta.agent?.cwd || postSnap.selectedWorkspaceCwd;
                if (targetCwd) {
                  ctx.scheduleAutoRefreshGit(hostId, targetCwd, {
                    delayMs: 900,
                    minIntervalMs: 3000,
                    reason: "stream",
                  });
                }
              }
            }
          }

          if (!gate.queued) break;
          nextForceFull = gate.forceFull;
        }
      } finally {
        gate.inFlight = false;
      }
    },


    loadEarlierStageTurns(
      hostId: string,
      agentId: string,
      targetTurnIndex?: number,
    ): Promise<number> {
      const tlKey = `${hostId}::${agentId}`;
      const inFlight = earlierStageLoads.get(tlKey);
      if (inFlight) return inFlight;
      const stage = getState().stages[tlKey];
      if (!stage) return Promise.resolve(0);
      const curStart = Math.max(0, Math.floor(stage.window_start_turn_index ?? 0));

      const load = (async () => {
        if (curStart === 0) {
          if (!stage.has_older_history) return 0;
          const prevOldest = stage.oldest_loaded_seq ?? stage.turns[0]?.anchor_seq ?? 0;
          const started = await orbitIpc.loadOlderAgentTimeline(hostId, agentId, 300);
          if (!started) {
            return 0;
          }
          // Immediately pull once (instant for local SQLite replica hits), then await
          // event-driven `timeline_changed` notifications (with exponential safety fallback up to
          // 800ms / 6s deadline) so high-latency remote Relay pages never busy-poll 50+ IPC calls.
          const deadlineMs = Date.now() + 6000;
          let sleepMs = 40;
          while (true) {
            await ctx.actions.pullStageDelta(hostId, agentId);
            const refreshed = getState().stages[tlKey];
            if (!refreshed) return 0;
            const oldest = refreshed.oldest_loaded_seq ?? refreshed.turns[0]?.anchor_seq ?? 0;
            // Streaming can append turns while the remote page is still pending.
            if (oldest > 0 && oldest < prevOldest) return 1;
            if (!refreshed.has_older_history) return 0;
            const remainingMs = deadlineMs - Date.now();
            if (remainingMs <= 0) break;
            await ctx.waitForTimelineSignal(tlKey, Math.min(sleepMs, remainingMs));
            sleepMs = Math.min(800, Math.round(sleepMs * 2.2));
          }
          return 0;
        }

        const sliceReq = computeEarlierTurnSliceRequest(curStart, OLDER_STAGE_TURN_PAGE_SIZE, targetTurnIndex);
        if (!sliceReq) return 0;
        const expectedFirstTurnKey = stage.turns[0]?.key ?? null;
        const olderTurns = await orbitIpc.getAgentStageTurnsSlice(
          hostId,
          agentId,
          sliceReq.startTurnIndex,
          sliceReq.count,
        );
        if (!Array.isArray(olderTurns) || olderTurns.length === 0) {
          return 0;
        }

        let prependedCount = 0;
        setState((s) => {
          const prev = s.stages[tlKey];
          const merged = mergePrependedStageTurns(
            prev,
            olderTurns,
            sliceReq.startTurnIndex,
            curStart,
            expectedFirstTurnKey,
          );
          if (!prev || !merged.applied) {
            return s;
          }
          prependedCount = merged.prependedCount;
          const nextStage: WindowedAgentStageView = {
            ...prev,
            turns: merged.turns,
            window_start_turn_index: merged.window_start_turn_index,
            total_turn_count: merged.total_turn_count,
            has_older_turns: merged.window_start_turn_index > 0 || Boolean(prev.has_older_history),
          };
          return {
            ...s,
            stages: applyStageCacheUpdate(s, tlKey, nextStage),
          };
        });
        return prependedCount;
      })().catch(() => 0).finally(() => earlierStageLoads.delete(tlKey));
      earlierStageLoads.set(tlKey, load);
      return load;
    },


    flushPendingSeenMarks(): void {
      flushPendingSeenMarks();
    },


    setDraftConfig(
      patch: {
        provider?: ProviderKind;
        acpAgentId?: string | null;
        model?: string | null;
        effort?: ReasoningEffort;
        fastMode?: boolean;
        mode?: SessionMode;
        profileId?: string | null;
        useWorktree?: boolean;
        worktreeBranch?: string;
        worktreeRepoPath?: string | null;
        workspaceId?: string | null;
      },
      opts?: { fromRemote?: boolean; syncLiveDraft?: boolean },
    ): void {
      const modeChanged =
        !opts?.fromRemote && patch.mode !== undefined && patch.mode !== "plan";
      const modeUpdatedAtMs = modeChanged ? Date.now() : 0;
      setState(
        (s) => {
          const nextProvider = patch.provider ?? s.draftProvider;
          const nextModels =
            patch.model !== undefined
              ? { ...s.draftModels, [nextProvider]: patch.model }
              : s.draftModels;
          return {
            ...s,
            draftProvider: nextProvider,
            draftAcpAgentId:
              patch.acpAgentId !== undefined ? patch.acpAgentId : s.draftAcpAgentId,
            draftModels: nextModels,
            draftEffort: patch.effort ?? s.draftEffort,
            draftFastMode: patch.fastMode ?? s.draftFastMode,
            draftMode: patch.mode ?? s.draftMode,
            draftModeUpdatedAtMs: modeChanged ? modeUpdatedAtMs : s.draftModeUpdatedAtMs,
            draftProfileId:
              patch.profileId !== undefined
                ? patch.profileId
                : patch.provider !== undefined || patch.model !== undefined
                  ? null
                  : s.draftProfileId,
            draftUseWorktreeOverride:
              patch.useWorktree !== undefined ? patch.useWorktree : s.draftUseWorktreeOverride,
            draftWorktreeBranch: patch.worktreeBranch ?? s.draftWorktreeBranch,
            draftWorktreeRepoPath:
              patch.worktreeRepoPath !== undefined
                ? patch.worktreeRepoPath
                : patch.useWorktree === false
                  ? null
                  : s.draftWorktreeRepoPath,
            draftWorkspaceId:
              patch.workspaceId !== undefined ? patch.workspaceId : s.draftWorkspaceId,
          };
        },
        true,
      );
      if (opts?.fromRemote || opts?.syncLiveDraft === false) {
        return;
      }
      const nextSnap = getState();
      if (nextSnap.selectedHostId) {
        const draftKey = `draft::${nextSnap.selectedHostId}`;
        const draftText = nextSnap.composerDrafts[draftKey] ?? "";
        const draftConfig: ComposerDraftConfig = {
          provider: nextSnap.draftProvider,
          acp_agent_id: nextSnap.draftAcpAgentId ?? null,
          model: nextSnap.draftModels[nextSnap.draftProvider] ?? null,
          effort: nextSnap.draftEffort,
          fast_mode: nextSnap.draftFastMode,
          mode: nextSnap.draftMode,
        };
        void orbitIpc.syncComposerDraft(
          nextSnap.selectedHostId,
          COMPOSER_DRAFT_NEW_SESSION_SCOPE,
          draftText,
          draftConfig,
          true,
        );
      }
      if (modeChanged && patch.mode !== undefined) {
        void orbitIpc.setAccountDefaultMode(patch.mode, modeUpdatedAtMs);
      }
      const uiPatch: import("@/lib/orbit-ipc").ClientUiPreferencesPatch = {};
      if (patch.provider !== undefined) uiPatch.default_provider = patch.provider;
      if (patch.model !== undefined) {
        uiPatch.default_model_by_provider = { [nextSnap.draftProvider]: patch.model };
      }
      if (patch.effort !== undefined) {
        uiPatch.default_effort_by_provider = { [nextSnap.draftProvider]: patch.effort };
      }
      if (patch.fastMode !== undefined) {
        uiPatch.default_fast_mode_by_provider = { [nextSnap.draftProvider]: patch.fastMode };
      }
      if (typeof patch.mode === "string" && patch.mode !== "plan") {
        uiPatch.default_session_mode = patch.mode;
      }
      if (Object.keys(uiPatch).length > 0) {
        void orbitIpc.updateUiPreferences(uiPatch);
      }
    },

    setDraftAccountSlot(hostId: string, provider: ProviderKind, slotId: string | null): void {
      const normalizedHost = hostId.trim();
      if (!normalizedHost) return;
      const scopeKey = `${normalizedHost}::${provider}`;
      const normalizedSlot = slotId?.trim() || null;
      setState(
        (s) => {
          if ((s.draftAccountSlots[scopeKey] ?? null) === normalizedSlot) {
            return s;
          }
          const next = { ...s.draftAccountSlots };
          if (normalizedSlot) {
            next[scopeKey] = normalizedSlot;
          } else {
            delete next[scopeKey];
          }
          return { ...s, draftAccountSlots: next };
        },
        true,
      );
    },

    setProjectAccountSlot(
      hostId: string,
      cwd: string,
      provider: ProviderKind,
      slotId: string | null,
    ): void {
      const key = projectAccountSlotKey(hostId, cwd, provider);
      if (!key) return;
      const normalizedSlot = slotId?.trim() || null;
      let changed = false;
      setState(
        (s) => {
          if ((s.projectAccountSlots[key] ?? null) === normalizedSlot) {
            return s;
          }
          changed = true;
          const next = { ...s.projectAccountSlots };
          if (normalizedSlot) {
            next[key] = normalizedSlot;
          } else {
            delete next[key];
          }
          return { ...s, projectAccountSlots: next };
        },
        true,
      );
      if (changed) {
        void orbitIpc.updateUiPreferences({
          project_account_slots: { [key]: normalizedSlot },
        });
      }
    },


    toggleActiveFastMode(action: "toggle" | "enable" | "disable" | boolean = "toggle"): void {
      const hostId = getState().selectedHostId;
      const detail = hostId ? getState().hostDetails[hostId] : undefined;
      const activeAgent =
        !getState().isDraftNewSession && hostId && getState().selectedAgentId
          ? detail?.agents.find((a) => a.agent_id === getState().selectedAgentId)
          : undefined;

      const availableProviders = detail?.host.available_providers ?? [];
      const draftProvider: ProviderKind =
        availableProviders.length > 0 && !availableProviders.includes(getState().draftProvider)
          ? (PROVIDERS.find((p) => availableProviders.includes(p.id))?.id ?? availableProviders[0])
          : getState().draftProvider;

      const activeProvider: ProviderKind = activeAgent ? activeAgent.provider : draftProvider;
      const rawModel = activeAgent ? activeAgent.model : (getState().draftModels[activeProvider] ?? null);
      const cat = getCatalogForProvider(detail?.provider_catalogs, activeProvider);
      const spec = resolveActiveModelSpec(cat, rawModel);
      const modelAllowsFast = modelSupportsFastMode(activeProvider, spec);
      const isDraft = !activeAgent;

      if (!modelAllowsFast && (isDraft || !activeAgent.fast_mode)) {
        if (isDraft && (action === false || action === "disable" || getState().draftFastMode)) {
          ctx.actions.setDraftConfig({ fastMode: false });
        }
        notifyToast(translateGlobal("composer.toastFastUnavailable"));
        return;
      }

      const current = activeAgent ? Boolean(activeAgent.fast_mode) : getState().draftFastMode;

      const next =
        action === true || action === "enable"
          ? true
          : action === false || action === "disable"
            ? false
            : !current;

      if (next && !modelAllowsFast) {
        notifyToast(translateGlobal("composer.toastFastUnavailable"));
        return;
      }

      if (activeAgent && hostId) {
        void orbitIpc
          .updateAgent({
            hostId,
            agentId: activeAgent.agent_id,
            fastMode: next,
          })
          .catch((err) => {
            notifyToast(translateGlobal("composer.modelConfigFailed", { error: String(err) }));
          });
      } else {
        ctx.actions.setDraftConfig({ fastMode: next });
      }
      notifyToast(
        next ? translateGlobal("composer.toastFastOn") : translateGlobal("composer.toastFastOff"),
      );
    },


    cycleActiveMode(): void {
      const cycle: SessionMode[] = ["default", "auto", "accept_edits", "full_access"];
      const snap = getState();
      if (snap.isDraftNewSession || !snap.selectedHostId || !snap.selectedAgentId) {
        const idx = cycle.findIndex((m) => m === snap.draftMode);
        const next = cycle[(idx + 1) % cycle.length];
        ctx.actions.setDraftConfig({ mode: next });
        notifyToast(
          translateGlobal("composer.modeSwitchedToast", {
            mode: modeLabel(next, translateGlobal),
          }),
        );
        return;
      }
      const detail = snap.hostDetails[snap.selectedHostId];
      const ag = detail?.agents.find((a) => a.agent_id === snap.selectedAgentId);
      if (!ag) return;
      const idx = cycle.findIndex((m) => m === ag.mode);
      const next = cycle[(idx + 1) % cycle.length];
      void orbitIpc
        .setSessionMode(snap.selectedHostId, ag.agent_id, next)
        .then(() => {
          notifyToast(
            translateGlobal("composer.modeSwitchedToast", {
              mode: modeLabel(next, translateGlobal),
            }),
          );
        })
        .catch((err) => {
          notifyToast(translateGlobal("composer.modeSwitchFailed", { error: String(err) }));
        });
    },


    setComposerDraft(
      text: string,
      opts?: { fromRemote?: boolean; immediate?: boolean },
    ): void {
      const snap = getState();
      const key = composerScopeKey(snap);
      if ((snap.composerDrafts[key] ?? "") === text) return;
      const prev = snap;
      // Update draft slice without broadcasting global `emitChange()` across unrelated components
      ctx.replaceStateSilent({
        ...getState(),
        composerDrafts: {
          ...getState().composerDrafts,
          [key]: text,
        },
      });
      const hadDraft = hasNonEmptyScopeDraft(prev, key);
      const hasDraft = hasNonEmptyScopeDraft(getState(), key);
      if (hasDraft) {
        draftPersistence.markDirty(key);
      } else {
        draftPersistence.removeScopes([key], false);
      }
      if (hadDraft !== hasDraft) {
        emitDraftPresenceChange();
      }
      emitComposerDraftChange();

      if (!opts?.fromRemote && snap.selectedHostId) {
        const isNewSessionDraft = snap.isDraftNewSession || !snap.selectedAgentId;
        const daemonScope = isNewSessionDraft
          ? COMPOSER_DRAFT_NEW_SESSION_SCOPE
          : (snap.selectedAgentId as string);
        const draftConfig: ComposerDraftConfig | null = isNewSessionDraft
          ? {
              provider: snap.draftProvider,
              acp_agent_id: snap.draftAcpAgentId ?? null,
              model: snap.draftModels[snap.draftProvider] ?? null,
              effort: snap.draftEffort,
              fast_mode: snap.draftFastMode,
              mode: snap.draftMode,
            }
          : null;
        void orbitIpc.syncComposerDraft(
          snap.selectedHostId,
          daemonScope,
          text,
          draftConfig,
          opts?.immediate ?? text.length === 0,
        );
      }
    },

    applyRemoteComposerDraft(
      hostId: string,
      scopeKey: string,
      draft: ComposerDraftState | null,
    ): void {
      const cleanHost = hostId.trim();
      const cleanScope = scopeKey.trim();
      if (!cleanHost || !cleanScope) return;
      const isNewDraft = cleanScope === COMPOSER_DRAFT_NEW_SESSION_SCOPE;
      const key = isNewDraft ? `draft::${cleanHost}` : `${cleanHost}::${cleanScope}`;
      const nextText = draft?.text ?? "";
      const prev = getState();
      if ((prev.composerDrafts[key] ?? "") !== nextText) {
        ctx.replaceStateSilent({
          ...prev,
          composerDrafts: {
            ...prev.composerDrafts,
            [key]: nextText,
          },
        });
        const hadDraft = hasNonEmptyScopeDraft(prev, key);
        const hasDraft = hasNonEmptyScopeDraft(getState(), key);
        if (hasDraft) {
          draftPersistence.markDirty(key);
        } else {
          draftPersistence.removeScopes([key], false);
        }
        if (hadDraft !== hasDraft) {
          emitDraftPresenceChange();
        }
        if (composerScopeKey(getState()) === key) {
          emitComposerDraftChange();
        }
      }

      if (isNewDraft && draft?.config && cleanHost === getState().selectedHostId) {
        const cfg = draft.config;
        const cur = getState();
        const patch: {
          provider?: ProviderKind;
          acpAgentId?: string | null;
          model?: string | null;
          effort?: ReasoningEffort;
          fastMode?: boolean;
          mode?: SessionMode;
        } = {};
        if (cfg.provider && cfg.provider !== cur.draftProvider) {
          patch.provider = cfg.provider;
        }
        const nextAcpId = cfg.acp_agent_id ?? null;
        if (
          (cfg.acp_agent_id !== undefined || patch.provider !== undefined) &&
          nextAcpId !== cur.draftAcpAgentId
        ) {
          patch.acpAgentId = nextAcpId;
        }
        const effectiveProvider = patch.provider ?? cur.draftProvider;
        const nextModel = cfg.model ?? null;
        if (
          (cfg.model !== undefined || patch.provider !== undefined) &&
          nextModel !== (cur.draftModels[effectiveProvider] ?? null)
        ) {
          patch.model = nextModel;
        }
        if (cfg.effort && cfg.effort !== cur.draftEffort) {
          patch.effort = cfg.effort;
        }
        if (cfg.fast_mode !== undefined && cfg.fast_mode !== null && cfg.fast_mode !== cur.draftFastMode) {
          patch.fastMode = cfg.fast_mode;
        }
        if (cfg.mode && cfg.mode !== cur.draftMode) {
          patch.mode = cfg.mode;
        }
        if (Object.keys(patch).length > 0) {
          ctx.actions.setDraftConfig(patch, { fromRemote: true });
        }
      }
    },

    syncComposerDraftScope(scopeKey: string, text: string, immediate: boolean = true): void {
      publishComposerDraftForScope(scopeKey, text, immediate);
    },

    async hydrateSyncedComposerDraftsForHost(hostId: string): Promise<void> {
      const cleanHost = hostId.trim();
      if (!cleanHost) return;
      try {
        const drafts = await orbitIpc.listSyncedComposerDrafts(cleanHost);
        for (const draft of drafts) {
          if (draft?.scope_key) {
            ctx.actions.applyRemoteComposerDraft(cleanHost, draft.scope_key, draft);
          }
        }
      } catch {
        // Best-effort hydration on connect/switch.
      }
    },


    setSlashDirective(directive: ComposerInlineDirective | null): void {
      const key = composerScopeKey(getState());
      setState((s) => ({
        ...s,
        slashDirectives: {
          ...s.slashDirectives,
          [key]: directive,
        },
      }));
      if (directive === "btw") {
        void ctx.actions.warmSideQuestionSession();
      }
    },


    addPastedAttachment(content: string): void {
      const key = composerScopeKey(getState());
      const lineCount = content.split("\n").length;
      const item: PastedAttachment = {
        id: `paste_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
        label: translateGlobal("composer.pastedTextLabel", { count: lineCount }),
        lineCount,
        content,
      };
      setState((s) => ({
        ...s,
        pastedAttachments: {
          ...s.pastedAttachments,
          [key]: [...(s.pastedAttachments[key] ?? []), item],
        },
      }));
    },


    removePastedAttachment(id: string): void {
      const key = composerScopeKey(getState());
      setState((s) => ({
        ...s,
        pastedAttachments: {
          ...s.pastedAttachments,
          [key]: (s.pastedAttachments[key] ?? []).filter((p) => p.id !== id),
        },
      }));
    },


    openMediaPreview(target: MediaPreviewTarget): void {
      setState((s) => ({ ...s, mediaPreviewTarget: target }));
    },


    closeMediaPreview(): void {
      setState((s) => ({ ...s, mediaPreviewTarget: null }));
    },


    insertCitationIntoComposer(citation: string): void {
      const clean = citation.trim();
      if (!clean) return;
      const key = composerScopeKey(getState());
      const current = getState().composerDrafts[key] ?? "";
      const sep = current.length === 0 || /\s$/.test(current) ? "" : " ";
      const next = `${current}${sep}\`${clean}\` `;
      setState((s) => ({
        ...s,
        composerDrafts: { ...s.composerDrafts, [key]: next },
      }));
      draftPersistence.markDirty(key);
      publishComposerDraftForScope(key, next, true);
      notifyToast(translateGlobal("composer.toastCited", { citation: clean }));
      ctx.actions.focusComposer();
    },


    quoteDiffLineToComposer(path: string, lineNumber: number | null, code: string): void {
      const key = composerScopeKey(getState());
      const item: DiffQuoteSnippet = {
        id: `quote_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
        path,
        lineNumber,
        code,
      };
      setState((s) => ({
        ...s,
        diffQuotes: {
          ...s.diffQuotes,
          [key]: [...(s.diffQuotes[key] ?? []), item],
        },
      }));
      ctx.actions.refreshSidebarView();
      ctx.actions.focusComposer();
    },


    appendToComposerDraft(text: string): void {
      const clean = text.trim();
      if (!clean) return;
      const key = composerScopeKey(getState());
      let nextDraftText = "";
      setState((s) => {
        const existing = (s.composerDrafts[key] ?? "").trimEnd();
        const nextText = existing ? `${existing}\n\n${clean}` : clean;
        nextDraftText = nextText;
        return {
          ...s,
          composerDrafts: {
            ...s.composerDrafts,
            [key]: nextText,
          },
        };
      });
      publishComposerDraftForScope(key, nextDraftText, true);
      ctx.actions.refreshSidebarView();
    },


    async dispatchDirectAgentPrompt(
      hostId: string,
      agentId: string,
      prompt: string,
      opts?: {
        displayPrompt?: string;
        badges?: PromptBadge[];
        steerImmediately?: boolean;
      },
    ): Promise<"sent" | "queued"> {
      const state = getState();
      const detail = state.hostDetails[hostId];
      const scopeKey = `${hostId}::${agentId}`;
      const activeAgent =
        detail?.agents.find((a) => a.agent_id === agentId) ??
        state.stages[scopeKey]?.agent;
      const supportsServerQueue = Boolean(detail?.host.supports_server_queue);
      const wantsSteer =
        opts?.steerImmediately ?? (state.activeTurnSendBehavior === "steer");
      const dispatchMode = resolvePromptDispatchMode(
        activeAgent,
        supportsServerQueue,
        isPersonalAgentCard(activeAgent) ? false : wantsSteer,
      );
      const displayPrompt = opts?.displayPrompt ?? prompt;
      const badges = opts?.badges;

      if (dispatchMode === "enqueue_server") {
        const queueId = `q_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
        await orbitIpc.enqueuePrompt(hostId, agentId, prompt, {
          displayPrompt,
          ...(badges ? { badges } : {}),
          queueId,
        });
        return "queued";
      }

      if (dispatchMode === "enqueue_local") {
        const queuedItem: QueuedPromptItem = {
          id: `q_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
          wirePrompt: prompt,
          displayText: displayPrompt,
          badges: badges ?? [],
          slashDirective: null,
          contexts: [],
          pastes: [],
          quotes: [],
        };
        setState((s) => ({
          ...s,
          queuedPrompts: {
            ...s.queuedPrompts,
            [scopeKey]: [...(s.queuedPrompts[scopeKey] ?? []), queuedItem],
          },
        }));
        return "queued";
      }

      await orbitIpc.sendPrompt(hostId, agentId, prompt, {
        displayPrompt,
        ...(badges ? { badges } : {}),
        ...(dispatchMode === "steer" ? { activeTurnBehavior: "steer" } : {}),
      });
      return "sent";
    },


    async dispatchInlineCodeEdit(
      params: InlineAiEditPromptParams,
    ): Promise<"sent" | "queued" | "composer"> {
      const built = buildInlineAiEditPrompt(params);
      const state = getState();
      const hostId = state.selectedHostId;
      const agentId = state.selectedAgentId;

      if (!hostId || state.isDraftNewSession || !agentId) {
        const key = composerScopeKey(state);
        setState((s) => {
          const existing = (s.composerDrafts[key] ?? "").trimEnd();
          const nextText = existing ? `${existing}\n\n${built.wirePrompt}` : built.wirePrompt;
          return {
            ...s,
            composerDrafts: {
              ...s.composerDrafts,
              [key]: nextText,
            },
          };
        });
        ctx.actions.refreshSidebarView();
        ctx.actions.focusComposer();
        notifyToast(translateGlobal("sidePanel.editorAiEditInsertedComposer"));
        return "composer";
      }

      const detail = state.hostDetails[hostId];
      const activeAgent = detail?.agents.find((a) => a.agent_id === agentId);
      const supportsServerQueue = Boolean(detail?.host.supports_server_queue);
      const dispatchMode = resolvePromptDispatchMode(
        activeAgent,
        supportsServerQueue,
        isPersonalAgentCard(activeAgent) ? false : state.activeTurnSendBehavior === "steer",
      );

      if (dispatchMode === "enqueue_server" || dispatchMode === "enqueue_local") {
        if (dispatchMode === "enqueue_server") {
          const queueId = `q_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
          await orbitIpc.enqueuePrompt(hostId, agentId, built.wirePrompt, {
            displayPrompt: built.displayPrompt,
            queueId,
          });
        } else {
          const key = `${hostId}::${agentId}`;
          const queuedItem: QueuedPromptItem = {
            id: `q_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
            wirePrompt: built.wirePrompt,
            displayText: built.displayPrompt,
            badges: [],
            slashDirective: null,
            contexts: [],
            pastes: [],
            quotes: [],
          };
          setState((s) => ({
            ...s,
            queuedPrompts: {
              ...s.queuedPrompts,
              [key]: [...(s.queuedPrompts[key] ?? []), queuedItem],
            },
          }));
        }
        notifyToast(
          translateGlobal("sidePanel.editorAiEditQueued", { range: built.rangeLabel }),
        );
        return "queued";
      }

      setState((s) =>
        s.selectedHostId === hostId && !s.isDraftNewSession && s.selectedAgentId === agentId
          ? { ...s, sessionScrollNonce: s.sessionScrollNonce + 1 }
          : s,
      );
      await orbitIpc.sendPrompt(hostId, agentId, built.wirePrompt, {
        displayPrompt: built.displayPrompt,
        ...(dispatchMode === "steer" ? { activeTurnBehavior: "steer" } : {}),
      });
      notifyToast(
        translateGlobal("sidePanel.editorAiEditDispatched", { range: built.rangeLabel }),
      );
      return "sent";
    },


    removeDiffQuote(id: string): void {
      const key = composerScopeKey(getState());
      setState((s) => ({
        ...s,
        diffQuotes: {
          ...s.diffQuotes,
          [key]: (s.diffQuotes[key] ?? []).filter((q) => q.id !== id),
        },
      }));
    },


    async ensureWorkspaceFiles(
      hostId: string,
      cwd: string,
      force = false,
      maxAgeMs?: number,
    ): Promise<void> {
      if (!hostId || !cwd || cwd === "~") return;
      const cacheKey = `${hostId}::${cwd}`;
      const hasCached = (getState().workspaceFilesCache[cacheKey]?.length ?? 0) > 0;
      if (!force && hasCached) {
        if (maxAgeMs === undefined) return;
        const lastFetchedAt = lastWorkspaceFilesFetchedAt.get(cacheKey) ?? 0;
        if (Date.now() - lastFetchedAt < maxAgeMs) return;
      }

      const existingFlight = inFlightWorkspaceFiles.get(cacheKey);
      if (existingFlight) {
        if (!force || existingFlight.force) {
          await existingFlight.promise;
          return;
        }
        await existingFlight.promise.catch(() => undefined);
      }

      const promise = (async () => {
        const files = await orbitIpc.getWorkspaceFiles(hostId, cwd, force);
        lastWorkspaceFilesFetchedAt.set(cacheKey, Date.now());
        if (files.length === 0 && !force) return;
        setState((s) => {
          const prev = s.workspaceFilesCache[cacheKey];
          if (prev && prev.length === files.length && prev.every((v, i) => v === files[i])) {
            return s;
          }
          const pinnedKeys =
            s.selectedHostId && s.selectedWorkspaceCwd
              ? new Set([`${s.selectedHostId}::${s.selectedWorkspaceCwd}`])
              : undefined;
          return {
            ...s,
            workspaceFilesCache: capRecordEntries(
              {
                ...s.workspaceFilesCache,
                [cacheKey]: files,
              },
              MAX_WORKSPACE_FILES_CACHE_ENTRIES,
              cacheKey,
              pinnedKeys,
            ),
          };
        });
      })();

      const entry = { promise, force };
      inFlightWorkspaceFiles.set(cacheKey, entry);
      try {
        await promise;
      } finally {
        if (inFlightWorkspaceFiles.get(cacheKey) === entry) {
          inFlightWorkspaceFiles.delete(cacheKey);
        }
      }
    },


    addContextMention(item: ContextMentionItem): void {
      const key = composerScopeKey(getState());
      const existing = getState().contextItems[key] ?? [];
      // Prevent duplicate file, git_diff, skill, folder, pr, or web mentions
      const duplicate = existing.some((x) => {
        if (x.kind === "file" && item.kind === "file") {
          return x.path.length > 0 && x.path === item.path;
        }
        if (x.kind === "git_diff" && item.kind === "git_diff") return x.staged === item.staged;
        if (x.kind === "skill" && item.kind === "skill") {
          return x.slug.toLowerCase() === item.slug.toLowerCase();
        }
        if (x.kind === "dom_element" && item.kind === "dom_element") {
          return x.selector === item.selector && x.pageUrl === item.pageUrl;
        }
        if (x.kind === "folder" && item.kind === "folder") return x.path === item.path;
        if (x.kind === "pr" && item.kind === "pr") return x.number === item.number;
        if (x.kind === "web" && item.kind === "web") return x.url === item.url;
        return false;
      });
      if (duplicate) return;

      setState((s) => ({
        ...s,
        contextItems: {
          ...s.contextItems,
          [key]: [...(s.contextItems[key] ?? []), item],
        },
      }));
    },


    removeContextMention(id: string): void {
      removeContextMentionInScope(composerScopeKey(getState()), id);
    },


    registerInlineMention(target: InlineMentionTarget): void {
      const key = composerScopeKey(getState());
      setState((s) => {
        const prev = s.inlineMentions[key] ?? [];
        const filtered =
          target.kind === "code_symbol"
            ? prev.filter(
                (m) =>
                  !(
                    m.kind === "code_symbol" &&
                    m.path === target.path &&
                    m.symbolName === target.symbolName &&
                    m.startLine === target.startLine
                  ),
              )
            : prev.filter((m) => m.token !== target.token);
        return {
          ...s,
          inlineMentions: {
            ...s.inlineMentions,
            [key]: [...filtered, target],
          },
        };
      });
    },


    unregisterInlineMention(token: string): void {
      const key = composerScopeKey(getState());
      setState((s) => {
        const prev = s.inlineMentions[key] ?? [];
        const next = prev.filter((m) => m.token !== token);
        if (next.length === prev.length) return s;
        return {
          ...s,
          inlineMentions: {
            ...s.inlineMentions,
            [key]: next,
          },
        };
      });
    },


    removeInlineMention(token: string): void {
      const key = composerScopeKey(getState());
      setState((s) => {
        const curDraft = s.composerDrafts[key] ?? "";
        const nextDraft = removeInlineMentionFromDraft(curDraft, token);
        const prevMentions = s.inlineMentions[key] ?? [];
        const nextMentions = prevMentions.filter((m) => m.token !== token);
        if (nextDraft === curDraft && nextMentions.length === prevMentions.length) {
          return s;
        }
        return {
          ...s,
          composerDrafts: {
            ...s.composerDrafts,
            [key]: nextDraft,
          },
          inlineMentions: {
            ...s.inlineMentions,
            [key]: nextMentions,
          },
        };
      });
    },


    captureActiveTerminalTail(): { label: string; lineCount: number; content: string } | null {
      const hostId = getState().selectedHostId;
      if (!hostId) return null;
      const activeTab =
        getState().terminalTabs.find(
          (t) => t.hostId === hostId && t.key === getState().activeTerminalTabKey,
        ) ?? getState().terminalTabs.find((t) => t.hostId === hostId);
      const slot = activeTab?.slot ?? 1;
      const ch = terminalChannels.get(`${hostId}::${slot}`);
      if (!ch || ch.chunks.length === 0) {
        notifyToast(translateGlobal("composer.toastNoTerminalOutput"));
        return null;
      }

      const decoder = new TextDecoder();
      const rawCombined = ch.chunks.map((b) => decoder.decode(b, { stream: true })).join("");
      const stripped = rawCombined.replace(
        // eslint-disable-next-line no-control-regex
        /[\u001b\u009b][[()#;?]*(?:[0-9]{1,4}(?:;[0-9]{0,4})*)?[0-9A-ORZcf-nqry=><]/g,
        "",
      );
      const tailLines = stripped
        .split(/\r?\n/)
        .map((l) => l.trimEnd())
        .filter((l) => l.length > 0)
        .slice(-80);

      if (tailLines.length === 0) {
        notifyToast(translateGlobal("composer.toastEmptyTerminalBuffer"));
        return null;
      }

      return {
        label: translateGlobal("composer.terminalLinesLabel", {
          title: activeTab?.title ?? translateGlobal("sidePanel.actionTerminal"),
          count: tailLines.length,
        }),
        lineCount: tailLines.length,
        content: tailLines.join("\n"),
      };
    },


    async stageAndAttachFile(file: File, valid?: () => boolean): Promise<void> {
      if (valid && !valid()) return;
      if (file.size > MAX_ATTACHMENT_BYTES) {
        notifyToast(translateGlobal("composer.toastAttachmentTooLarge", { name: file.name }));
        return;
      }

      const scopeKey = composerScopeKey(getState());
      const hostId = getState().selectedHostId;
      const isImage = file.type.startsWith("image/");

      if (isImage) {
        const previewUrl = URL.createObjectURL(file);
        const name = file.name || `screenshot-${Date.now()}.png`;
        const id = `img_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
        ctx.actions.addContextMention({
          id,
          kind: "image",
          filename: name,
          path: "",
          previewUrl,
          sizeBytes: file.size,
          localFile: file,
          uploading: Boolean(hostId),
        });
        if (hostId) {
          await uploadContextAttachmentToHost(scopeKey, id, file, name, hostId, false);
        } else {
          notifyToast(translateGlobal("composer.toastSelectHostUpload"));
        }
        return;
      }

      const buf = await file.arrayBuffer();
      if ((valid && !valid()) || hostId !== getState().selectedHostId || scopeKey !== composerScopeKey(getState())) return;
      const rawBytes = new Uint8Array(buf);
      const mediaKind = detectRichMediaKind(file.name, file.type);

      if (mediaKind) {
        const name = file.name || `attachment-${Date.now()}.${mediaKind === "pdf" ? "pdf" : mediaKind === "audio" ? "mp3" : "mp4"}`;
        const id = `${mediaKind}_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
        const mimeType = file.type || defaultMimeForMedia(name, mediaKind);
        const previewUrl = URL.createObjectURL(file);
        const pdfPageCount = mediaKind === "pdf" ? estimatePdfPageCount(rawBytes) : null;
        ctx.actions.addContextMention({
          id,
          kind: "file",
          path: "",
          filename: name,
          sizeBytes: file.size,
          localFile: file,
          uploading: Boolean(hostId),
          mediaKind,
          mimeType,
          pdfPageCount,
          previewUrl,
        });
        if (hostId) {
          await uploadContextAttachmentToHost(scopeKey, id, file, name, hostId, false);
        } else {
          notifyToast(translateGlobal("composer.toastSelectHostUpload"));
        }
        return;
      }

      // Text / code files <= 64 KiB without NUL bytes: inline into pastedAttachments
      if (isLikelyTextFile(file, rawBytes)) {
        const text = new TextDecoder().decode(rawBytes);
        const lineCount = text.split("\n").length;
        setState((s) => ({
          ...s,
          pastedAttachments: {
            ...s.pastedAttachments,
            [scopeKey]: [
              ...(s.pastedAttachments[scopeKey] ?? []),
              {
                id: `file_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
                label: translateGlobal("composer.fileLinesLabel", {
                  name: file.name,
                  count: lineCount,
                }),
                filename: file.name,
                lineCount,
                content: `// File: ${file.name}\n${text}`,
              },
            ],
          },
        }));
        return;
      }

      const name = file.name || `attachment-${Date.now()}.bin`;
      const id = `fref_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      ctx.actions.addContextMention({
        id,
        kind: "file",
        path: "",
        filename: name,
        sizeBytes: file.size,
        localFile: file,
        uploading: Boolean(hostId),
      });
      if (hostId) {
        await uploadContextAttachmentToHost(scopeKey, id, file, name, hostId, false);
      } else {
        notifyToast(translateGlobal("composer.toastSelectHostUpload"));
      }
    },


    async submitSlashCompact(extraFocus = ""): Promise<void> {
      const hostId = getState().selectedHostId;
      const agentId = getState().selectedAgentId;
      if (!hostId || getState().isDraftNewSession || !agentId) {
        notifyToast(translateGlobal("composer.toastSessionRequiredCompact"));
        return;
      }
      const detail = getState().hostDetails[hostId];
      const activeAgent = detail?.agents.find((a) => a.agent_id === agentId);
      const provider = activeAgent?.provider ?? getState().draftProvider;
      const cwd = activeAgent?.cwd || getState().selectedWorkspaceCwd || "~";
      const composed = await orbitIpc.composePrompt({
        provider,
        raw_text: extraFocus.trim(),
        explicit_directive: "compact",
        host_id: hostId,
        cwd,
        contexts: [],
        quotes: [],
        pastes: [],
      });

      const liveState = getState();
      const liveDetail = liveState.hostDetails[hostId];
      const liveAgent = liveDetail?.agents.find((a) => a.agent_id === agentId);
      const supportsServerQueue = Boolean(liveDetail?.host.supports_server_queue);
      const dispatchMode = resolvePromptDispatchMode(
        liveAgent,
        supportsServerQueue,
        isPersonalAgentCard(liveAgent) ? false : liveState.activeTurnSendBehavior === "steer",
      );

      if (dispatchMode === "enqueue_server") {
        const queueId = `q_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
        await orbitIpc.enqueuePrompt(hostId, agentId, composed.wire_prompt, {
          displayPrompt: composed.display_prompt,
          badges: composed.badges,
          queueId,
        });
        return;
      }

      if (dispatchMode === "enqueue_local") {
        const key = `${hostId}::${agentId}`;
        const queuedItem: QueuedPromptItem = {
          id: `q_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
          wirePrompt: composed.wire_prompt,
          displayText: composed.display_prompt,
          badges: composed.badges,
          slashDirective: "compact",
          contexts: [],
          pastes: [],
          quotes: [],
        };
        setState((s) => ({
          ...s,
          queuedPrompts: {
            ...s.queuedPrompts,
            [key]: [...(s.queuedPrompts[key] ?? []), queuedItem],
          },
        }));
        return;
      }

      await orbitIpc.sendPrompt(hostId, agentId, composed.wire_prompt, {
        displayPrompt: composed.display_prompt,
        badges: composed.badges,
        ...(dispatchMode === "steer" ? { activeTurnBehavior: "steer" } : {}),
      });
    },


    async submitComposer(steerImmediately = false): Promise<void> {
      const state = getState();
      const hostId = state.selectedHostId;
      if (!hostId) return;

      const key = composerScopeKey(state);
      const rawDraft = (state.composerDrafts[key] ?? "").trim();
      const submission = resolveComposerSubmission(state.slashDirectives[key] ?? null, rawDraft);

      // Local commands must remain available even while a main prompt is uploading or queued.
      if (submission.kind !== "prompt") {
        const clearDirectiveDraft = () => {
          setState((s) => ({
            ...s,
            composerDrafts: { ...s.composerDrafts, [key]: "" },
            slashDirectives: { ...s.slashDirectives, [key]: null },
          }));
          draftPersistence.flushNow();
        };
        if (submission.kind === "btw") {
          clearDirectiveDraft();
          const opened = ctx.actions.openSideQuestionTab({
            newThread: true,
            title: formatSideQuestionTabTitle(submission.text),
            skipWarm: Boolean(submission.text),
            source: "user",
          });
          if (submission.text) {
            const agentId = state.isDraftNewSession ? null : state.selectedAgentId;
            const currentAgent =
              agentId ? state.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId) : null;
            void ctx.actions.submitSideQuestion(submission.text, {
              hostId,
              scopeKey: opened.scopeKey,
              threadKey: opened.threadKey,
              isDraftNewSession: state.isDraftNewSession || !agentId,
              agentId,
              workspaceCwd: currentAgent?.cwd || state.selectedWorkspaceCwd || "~",
              draftProvider: state.draftProvider,
              draftAcpAgentId: state.draftAcpAgentId,
              draftModels: state.draftModels,
              forceFreshFork: true,
            });
          }
          return;
        }

        const agentId = state.isDraftNewSession ? null : state.selectedAgentId;
        const activeGoal = selectActiveGoalForAgent(state.hostDetails[hostId], agentId);
        if (submission.kind === "goal_clear") {
          clearDirectiveDraft();
          if (!activeGoal) {
            notifyToast(translateGlobal("composer.toastNoActiveGoal"));
            return;
          }
          void ctx.actions.controlGoalRun(hostId, activeGoal.goal_id, "cancel");
          return;
        }
        if (submission.kind === "goal_edit") {
          clearDirectiveDraft();
          if (!activeGoal) {
            notifyToast(translateGlobal("composer.toastNoActiveGoal"));
            return;
          }
          ctx.actions.openGoalEditDialog(hostId, activeGoal);
          return;
        }
        if (submission.kind === "goal_inspect") {
          if (activeGoal) {
            clearDirectiveDraft();
            ctx.actions.openGoalEditDialog(hostId, activeGoal);
            return;
          }
          notifyToast(translateGlobal("composer.toastGoalObjectiveRequired"));
          ctx.actions.focusComposer();
          return;
        }
        return;
      }

      if (submittingComposerScopes.has(key)) return;
      submittingComposerScopes.add(key);
      try {
        await ctx.actions._submitComposerUnlocked(hostId, key, steerImmediately, rawDraft, submission.directive);
      } finally {
        submittingComposerScopes.delete(key);
      }
    },


    async _submitComposerUnlocked(
      hostId: string,
      key: string,
      steerImmediately: boolean,
      rawDraft: string,
      storedDirective: SlashDirective | null,
      options?: { replaceExistingGoalConfirmed?: boolean },
    ): Promise<void> {
      // Snapshot ALL routing and draft config fields up front before any async upload/diff/compose
      // awaits so switching Agent or Workspace mid-submit can never misroute the prompt or settings.
      const initialHostDetail = getState().hostDetails[hostId];
      const initialIsDraft = getState().isDraftNewSession || !getState().selectedAgentId;
      const initialAgentId = initialIsDraft ? null : getState().selectedAgentId;
      const initialActiveAgent = initialAgentId
        ? (initialHostDetail?.agents.find((a) => a.agent_id === initialAgentId) ?? null)
        : null;
      const submitTarget = {
        hostId,
        scopeKey: key,
        isDraftNewSession: initialIsDraft,
        agentId: initialAgentId,
        workspaceCwd: getState().selectedWorkspaceCwd || "~",
        draftProvider: getState().draftProvider,
        draftAcpAgentId: getState().draftAcpAgentId,
        draftModels: { ...getState().draftModels },
        draftAccountSlots: { ...getState().draftAccountSlots },
        projectAccountSlots: { ...getState().projectAccountSlots },
        draftEffort: getState().draftEffort,
        draftFastMode: getState().draftFastMode,
        draftMode: getState().draftMode,
        draftProfileId: getState().draftProfileId,
        draftWorkspaceId: getState().draftWorkspaceId,
        draftUseWorktree: getState().draftUseWorktreeOverride ?? getState().draftUseWorktree,
        draftUseWorktreeOverride: getState().draftUseWorktreeOverride,
        draftWorktreeBranch: getState().draftWorktreeBranch,
        draftWorktreeRepoPath: getState().draftWorktreeRepoPath,
        worktreeBranchPrefix: getState().worktreeBranchPrefix,
        providerForCompose: initialActiveAgent
          ? initialActiveAgent.provider
          : resolveAvailableDraftProvider(initialHostDetail, getState().draftProvider),
      };

      const initialContexts = getState().contextItems[submitTarget.scopeKey] ?? [];
      const registeredInline = getState().inlineMentions[submitTarget.scopeKey] ?? [];
      const pastes = getState().pastedAttachments[submitTarget.scopeKey] ?? [];
      const quotes = getState().diffQuotes[submitTarget.scopeKey] ?? [];

      // Intercept standalone immediate UI/mode slash commands typed & submitted directly via Enter
      // so they never leak as literal `/ask` / `/diff` / `/new` prompts to the LLM.
      if (
        !storedDirective &&
        initialContexts.length === 0 &&
        pastes.length === 0 &&
        quotes.length === 0 &&
        /^\/[a-z0-9_-]+$/i.test(rawDraft)
      ) {
        const standaloneCmd = rawDraft.toLowerCase();
        const modeMap: Record<string, SessionMode> = {
          "/ask": "default",
          "/supervised": "default",
          "/auto": "auto",
          "/edits": "accept_edits",
          "/full": "full_access",
        };
        const immediateMode = modeMap[standaloneCmd];
        if (immediateMode) {
          clearScopeDraft(submitTarget.scopeKey);
          const toast = translateGlobal("composer.modeSwitchedToast", {
            mode: modeLabel(immediateMode, translateGlobal),
          });
          if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
            ctx.actions.setDraftConfig({ mode: immediateMode });
            notifyToast(toast);
          } else {
            try {
              await orbitIpc.setSessionMode(submitTarget.hostId, submitTarget.agentId, immediateMode);
              notifyToast(toast);
            } catch (err) {
              notifyToast(translateGlobal("composer.modeSwitchFailed", { error: String(err) }));
            }
          }
          return;
        }
        const uiActions: Record<string, () => void> = {
          "/diff": () => ctx.actions.toggleReviewTab(),
          "/files": () => ctx.actions.openFilesExplorerTab(),
          "/browser": () => ctx.actions.openBrowserTab(),
          "/terminal": () => ctx.actions.toggleTerminalTab(),
          "/new": () => ctx.actions.startNewThreadDraft(),
          "/settings": () => ctx.actions.openSettings(),
        };
        if (uiActions[standaloneCmd]) {
          clearScopeDraft(submitTarget.scopeKey);
          uiActions[standaloneCmd]();
          return;
        }
        if (standaloneCmd === "/export" || standaloneCmd === "/copy") {
          if (!submitTarget.isDraftNewSession && submitTarget.agentId) {
            clearScopeDraft(submitTarget.scopeKey);
            if (standaloneCmd === "/export") {
              ctx.actions.openExportDialog(submitTarget.hostId, submitTarget.agentId);
            } else {
              void ctx.actions.openCopyCodeBlocksModal(submitTarget.hostId, submitTarget.agentId);
            }
          } else {
            notifyToast(
              translateGlobal(
                standaloneCmd === "/export"
                  ? "composer.toastSessionRequiredExport"
                  : "composer.toastSessionRequiredCopy",
              ),
            );
          }
          return;
        }
      }

      // Ensure every attached image/file has completed uploading to the target `submitTarget.hostId`
      // BEFORE composing the wire prompt or clearing the composer draft.
      if (initialContexts.some((ctx) => ctx.kind === "image" || ctx.kind === "file")) {
        try {
          const pendingPromises: Promise<void>[] = [];
          for (const ctx of initialContexts) {
            const inflight = inflightAttachmentUploads.get(ctx.id);
            if (inflight) {
              pendingPromises.push(inflight);
            }
          }
          if (pendingPromises.length > 0) {
            await Promise.all(pendingPromises);
          }

          const refreshedContexts = getState().contextItems[submitTarget.scopeKey] ?? [];
          for (const ctx of refreshedContexts) {
            if (
              (ctx.kind === "image" || ctx.kind === "file") &&
              ctx.localFile &&
              (ctx.stagedHostId !== submitTarget.hostId || !ctx.path)
            ) {
              const fname = ctx.filename || ctx.localFile.name || "attachment.bin";
              await uploadContextAttachmentToHost(
                submitTarget.scopeKey,
                ctx.id,
                ctx.localFile,
                fname,
                submitTarget.hostId,
                true,
              );
            }
          }
        } catch (err) {
          notifyToast(translateGlobal("composer.toastUploadFailed", { error: String(err) }));
          return;
        }
      }

      const existingContexts = getState().contextItems[submitTarget.scopeKey] ?? [];

      // Resolve any inline `@tokens` still present in `rawDraft` without showing attachment boxes
      const cwd = submitTarget.workspaceCwd;
      const cachedWorkspaceFiles =
        getState().workspaceFilesCache[`${submitTarget.hostId}::${cwd}`] ?? [];
      const resolvedInlineContexts: ContextMentionItem[] = [];
      for (const m of registeredInline) {
        if (!containsInlineMentionToken(rawDraft, m.token)) continue;
        if (m.kind === "file") {
          resolvedInlineContexts.push({ id: `inl_${m.path}`, kind: "file", path: m.path });
        } else if (m.kind === "git_diff") {
          resolvedInlineContexts.push({
            id: `inl_diff_${m.staged ? "s" : "w"}`,
            kind: "git_diff",
            staged: m.staged,
            label: m.label,
          });
        } else if (m.kind === "terminal_output") {
          resolvedInlineContexts.push({
            id: "inl_term",
            kind: "terminal_output",
            label: m.label,
            lineCount: m.lineCount,
            content: m.content,
          });
        } else if (m.kind === "code_symbol") {
          resolvedInlineContexts.push({
            id: `inl_sym_${m.path}_${m.symbolName}_${m.startLine}`,
            kind: "code_symbol",
            path: m.path,
            startLine: m.startLine,
            endLine: m.endLine,
            symbolName: m.symbolName,
            symbolKind: m.symbolKind,
            signature: m.signature ?? null,
            container: m.container ?? null,
            language: m.language,
          });
        } else if (m.kind === "folder") {
          const { fileCount, treeSummary } = buildFolderTreeSummary(m.path, cachedWorkspaceFiles);
          resolvedInlineContexts.push({
            id: `inl_dir_${m.path}`,
            kind: "folder",
            path: m.path,
            fileCount: fileCount || m.fileCount,
            treeSummary,
          });
        } else if (m.kind === "pr") {
          resolvedInlineContexts.push({
            id: `inl_pr_${m.number}`,
            kind: "pr",
            number: m.number,
            title: m.title,
            url: m.url ?? null,
            state: m.state ?? null,
            headRef: m.headRef ?? null,
            baseRef: m.baseRef ?? null,
            summary: m.summary ?? null,
          });
        } else if (m.kind === "web" && isValidHttpsReferenceUrl(m.url)) {
          resolvedInlineContexts.push({
            id: `inl_web_${m.url}`,
            kind: "web",
            url: m.url,
            label: m.label,
          });
        }
      }

      const mergedContexts: ContextMentionItem[] = [...existingContexts];
      for (const rc of resolvedInlineContexts) {
        const dup = mergedContexts.some((x) => {
          if (x.kind === "file" && rc.kind === "file") return x.path === rc.path;
          if (x.kind === "git_diff" && rc.kind === "git_diff") return x.staged === rc.staged;
          if (x.kind === "terminal_output" && rc.kind === "terminal_output") return true;
          if (x.kind === "code_symbol" && rc.kind === "code_symbol") {
            return (
              x.path === rc.path &&
              x.symbolName === rc.symbolName &&
              x.startLine === rc.startLine
            );
          }
          if (x.kind === "folder" && rc.kind === "folder") return x.path === rc.path;
          if (x.kind === "pr" && rc.kind === "pr") return x.number === rc.number;
          if (x.kind === "web" && rc.kind === "web") return x.url === rc.url;
          return false;
        });
        if (!dup) mergedContexts.push(rc);
      }

      // Resolve line-numbered code snippets for any cited `@symbol` mentions (bounded & file-deduplicated)
      const symbolContexts = mergedContexts.filter(
        (c): c is Extract<ContextMentionItem, { kind: "code_symbol" }> =>
          c.kind === "code_symbol" && !c.snippet,
      );
      const resolvedSymbolSnippets = new Map<string, string>();
      if (symbolContexts.length > 0 && cwd && cwd !== "~") {
        const uniquePaths = Array.from(new Set(symbolContexts.map((s) => s.path))).slice(0, 8);
        const fileTextByPath = new Map<string, string>();
        await Promise.all(
          uniquePaths.map(async (relPath) => {
            try {
              const view = await orbitIpc.readWorkspaceFile(submitTarget.hostId, cwd, relPath);
              if (view.content_kind === "text" && view.content) {
                fileTextByPath.set(relPath, view.content);
              }
            } catch {
              // Gracefully fall back to signature + path:lines metadata if file read fails
            }
          }),
        );
        for (const sym of symbolContexts) {
          const text = fileTextByPath.get(sym.path);
          if (!text) continue;
          const snippet = extractLineSnippet(text, sym.startLine, sym.endLine, 6000);
          if (snippet) {
            resolvedSymbolSnippets.set(sym.id, snippet);
          }
        }
      }
      const supportsCommandKernelV2 = Boolean(
        getState().hostDetails[submitTarget.hostId]?.host.supports_command_kernel_v2,
      );
      const isReviewDraft =
        storedDirective === "review" ||
        (!storedDirective && /^\/review(?:\s|$)/i.test(rawDraft));
      const needsWorkingDiff =
        (!supportsCommandKernelV2 && isReviewDraft) ||
        mergedContexts.some((c) => c.kind === "git_diff" && !c.staged);
      const needsStagedDiff = mergedContexts.some((c) => c.kind === "git_diff" && c.staged);

      let workingDiffText: string | null = null;
      let stagedDiffText: string | null = null;
      let customCommandBadge: PromptBadge | null = null;
      let customCommandDisplayText: string | null = null;
      let resolvedCommandInvocation: SlashCommandInvocation | null = null;
      let effectiveModeOverride: SessionMode | null = null;
      let forceQueueIfBusyNonPlan = false;
      let resolvedLeadingCommand: string | null = null;
      let composed: Awaited<ReturnType<typeof orbitIpc.composePrompt>>;
      try {
        if (needsWorkingDiff) {
          await orbitIpc.fetchGitDiff(submitTarget.hostId, cwd, null, false);
          const gr = await orbitIpc.getGitReview(submitTarget.hostId, cwd, null);
          if (gr.raw_diff.trim()) workingDiffText = gr.raw_diff;
        }
        if (needsStagedDiff) {
          await orbitIpc.fetchGitDiff(submitTarget.hostId, cwd, null, true);
          const gr = await orbitIpc.getGitReview(submitTarget.hostId, cwd, null);
          if (gr.raw_diff.trim()) stagedDiffText = gr.raw_diff;
        }

        const providerForCompose: ProviderKind = submitTarget.providerForCompose;
        const hostDetailNow = getState().hostDetails[submitTarget.hostId];
        const hostSkills = hostDetailNow?.managed_skills ?? [];
        const nonSkillContexts = mergedContexts.filter((c) => c.kind !== "skill");

        const contextInputs: ComposerContextInput[] = [];
        for (const ctx of nonSkillContexts) {
          switch (ctx.kind) {
            case "image":
              contextInputs.push({ kind: "image", path: ctx.path, filename: ctx.filename });
              break;
            case "file": {
              if (ctx.stagedHostId) {
                const fname = ctx.filename || ctx.path;
                if (ctx.mediaKind === "pdf") {
                  contextInputs.push({ kind: "pdf", path: ctx.path, filename: fname });
                } else if (ctx.mediaKind === "audio") {
                  contextInputs.push({ kind: "audio", path: ctx.path, filename: fname });
                } else if (ctx.mediaKind === "video") {
                  contextInputs.push({ kind: "video", path: ctx.path, filename: fname });
                } else {
                  contextInputs.push({
                    kind: "staged_file",
                    path: ctx.path,
                    filename: fname,
                  });
                }
              } else {
                contextInputs.push({ kind: "workspace_file", path: ctx.path });
              }
              break;
            }
            case "git_diff":
              contextInputs.push({
                kind: "git_diff",
                staged: ctx.staged,
                label: ctx.label,
                diff_text: ctx.staged ? stagedDiffText : workingDiffText,
              });
              break;
            case "terminal_output":
              contextInputs.push({
                kind: "terminal_output",
                label: ctx.label,
                content: ctx.content,
              });
              break;
            case "code_symbol":
              contextInputs.push({
                kind: "code_symbol",
                name: ctx.symbolName,
                symbol_kind: ctx.symbolKind,
                path: ctx.path,
                start_line: ctx.startLine,
                end_line: ctx.endLine,
                signature: ctx.signature ?? null,
                container: ctx.container ?? null,
                language: ctx.language,
                snippet: ctx.snippet ?? resolvedSymbolSnippets.get(ctx.id) ?? null,
              });
              break;
            case "dom_element":
              contextInputs.push({
                kind: "dom_element",
                selector: ctx.selector,
                tag: ctx.tag,
                text_preview: ctx.textPreview,
                attributes: ctx.attributes,
                computed_box: ctx.computedBox ?? null,
                outer_html_excerpt: ctx.outerHtmlExcerpt,
                page_url: ctx.pageUrl,
              });
              break;
            case "folder": {
              const fallbackTree =
                ctx.treeSummary ??
                buildFolderTreeSummary(ctx.path, cachedWorkspaceFiles).treeSummary;
              contextInputs.push({
                kind: "workspace_folder",
                path: ctx.path,
                file_count: ctx.fileCount,
                tree_summary: fallbackTree || null,
              });
              break;
            }
            case "pr":
              contextInputs.push({
                kind: "pull_request",
                number: ctx.number,
                title: ctx.title,
                url: ctx.url ?? null,
                state: ctx.state ?? null,
                head_ref: ctx.headRef ?? null,
                base_ref: ctx.baseRef ?? null,
                summary: ctx.summary ?? null,
              });
              break;
            case "web":
              if (isValidHttpsReferenceUrl(ctx.url)) {
                contextInputs.push({
                  kind: "web_url",
                  url: ctx.url,
                  label: ctx.label,
                });
              }
              break;
          }
        }

        const mappedQuotes = quotes.map((q) => ({
          path: q.path,
          line_number: q.lineNumber,
          code: q.code,
        }));
        const mappedPastes = pastes.map((p) => ({
          label: p.label,
          filename: p.filename ?? null,
          content: p.content,
        }));

        const trimmedSlashCandidate = rawDraft.trimStart();
        if (storedDirective !== null || trimmedSlashCandidate.startsWith("/")) {
          const slashRawText = storedDirective
            ? `/${storedDirective}${rawDraft.trim() ? ` ${rawDraft}` : ""}`
            : rawDraft;
          const plan = await orbitIpc.resolveSlashInput({
            host_id: submitTarget.hostId,
            cwd,
            agent_id: submitTarget.isDraftNewSession ? null : submitTarget.agentId,
            acp_agent_id:
              providerForCompose === "acp"
                ? initialActiveAgent
                  ? (initialActiveAgent.acp_agent_id ?? null)
                  : submitTarget.draftAcpAgentId
                : null,
            raw_text: slashRawText,
            contexts: contextInputs,
            quotes: mappedQuotes,
            pastes: mappedPastes,
            platform: "desktop",
            is_draft_session: submitTarget.isDraftNewSession,
            is_from_human: true,
            provider: providerForCompose,
            active_mode: initialActiveAgent ? initialActiveAgent.mode : submitTarget.draftMode,
            fast_mode_enabled: Boolean(
              initialActiveAgent ? initialActiveAgent.fast_mode : submitTarget.draftFastMode,
            ),
            supports_command_kernel_v2: supportsCommandKernelV2,
            managed_skills: hostSkills,
          });

          const isStillOnSubmitOriginNow = () =>
            getState().selectedHostId === submitTarget.hostId &&
            (getState().isDraftNewSession || !getState().selectedAgentId) ===
              submitTarget.isDraftNewSession &&
            (submitTarget.isDraftNewSession || getState().selectedAgentId === submitTarget.agentId);

          if (plan.kind === "error") {
            notifyToast(plan.error_message || translateGlobal("common.actionFailed"));
            return;
          }

          if (plan.kind === "open_goal_panel") {
            const activeGoal = selectActiveGoalForAgent(hostDetailNow, submitTarget.agentId);
            const sub = plan.subaction ?? "open";
            if (sub === "stop" || sub === "pause" || sub === "resume") {
              clearScopeDraft(submitTarget.scopeKey, true);
              if (!activeGoal) {
                notifyToast(translateGlobal("composer.toastNoActiveGoal"));
                return;
              }
              const act = sub === "stop" ? "cancel" : sub;
              void ctx.actions.controlGoalRun(submitTarget.hostId, activeGoal.goal_id, act);
              return;
            }
            if (activeGoal) {
              clearScopeDraft(submitTarget.scopeKey, true);
              ctx.actions.openGoalEditDialog(submitTarget.hostId, activeGoal);
              return;
            }
            notifyToast(translateGlobal("composer.toastGoalObjectiveRequired"));
            ctx.actions.focusComposer();
            return;
          }

          if (plan.kind === "set_mode") {
            clearScopeDraft(submitTarget.scopeKey, true);
            if (!plan.target_mode) {
              ctx.actions.openSettings("permissions");
              return;
            }
            const nextMode = plan.target_mode;
            const toast = translateGlobal("composer.modeSwitchedToast", {
              mode: modeLabel(nextMode, translateGlobal),
            });
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              ctx.actions.setDraftConfig({ mode: nextMode });
              notifyToast(toast);
            } else {
              await orbitIpc.setSessionMode(submitTarget.hostId, submitTarget.agentId, nextMode);
              notifyToast(toast);
            }
            return;
          }

          if (plan.kind === "set_model") {
            const desired = (plan.target_model ?? "").trim();
            if (!desired) {
              clearScopeDraft(submitTarget.scopeKey, true);
              if (isStillOnSubmitOriginNow()) {
                dispatchOpenComposerModelPicker();
              } else {
                ctx.actions.openSettings("agents");
              }
              return;
            }
            const cat = getCatalogForProvider(
              hostDetailNow?.provider_catalogs,
              providerForCompose,
            );
            const qLower = desired.toLowerCase();
            const matched =
              cat.models.find((m) => m.id.toLowerCase() === qLower) ??
              cat.models.find((m) => m.label.toLowerCase() === qLower) ??
              cat.models.find(
                (m) =>
                  m.id.toLowerCase().includes(qLower) ||
                  m.label.toLowerCase().includes(qLower),
              );
            const targetModelId = matched?.id ?? desired;
            if (cat.models.length > 0 && !matched && providerForCompose !== "acp") {
              notifyToast(
                translateGlobal("composer.toastModelNotFound", { query: desired }),
              );
              return;
            }
            clearScopeDraft(submitTarget.scopeKey, true);
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              ctx.actions.setDraftConfig({ model: targetModelId });
            } else {
              const curEffort = initialActiveAgent?.effort ?? submitTarget.draftEffort;
              await orbitIpc.setAgentConfig(
                submitTarget.hostId,
                submitTarget.agentId,
                targetModelId,
                curEffort,
              );
            }
            notifyToast(
              translateGlobal("composer.toastModelSwitched", {
                model: matched?.label ?? targetModelId,
              }),
            );
            return;
          }

          if (plan.kind === "set_effort") {
            if (!plan.target_effort) {
              clearScopeDraft(submitTarget.scopeKey, true);
              if (isStillOnSubmitOriginNow()) {
                dispatchOpenComposerModelPicker();
              } else {
                ctx.actions.openSettings("agents");
              }
              return;
            }
            clearScopeDraft(submitTarget.scopeKey, true);
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              ctx.actions.setDraftConfig({ effort: plan.target_effort });
            } else {
              const curModel =
                initialActiveAgent?.model ??
                submitTarget.draftModels[providerForCompose] ??
                null;
              await orbitIpc.setAgentConfig(
                submitTarget.hostId,
                submitTarget.agentId,
                curModel,
                plan.target_effort,
              );
            }
            notifyToast(
              translateGlobal("composer.toastEffortSwitched", { effort: plan.target_effort }),
            );
            return;
          }

          if (plan.kind === "set_fast_mode") {
            clearScopeDraft(submitTarget.scopeKey, true);
            const act =
              plan.fast_mode_enabled === true
                ? "enable"
                : plan.fast_mode_enabled === false
                  ? "disable"
                  : "toggle";
            if (isStillOnSubmitOriginNow()) ctx.actions.toggleActiveFastMode(act);
            return;
          }

          if (plan.kind === "ask_btw") {
            clearScopeDraft(submitTarget.scopeKey);
            const questionText = plan.argument_text.trim();
            const opened = isStillOnSubmitOriginNow()
              ? ctx.actions.openSideQuestionTab({
                  newThread: true,
                  title: formatSideQuestionTabTitle(questionText),
                  skipWarm: Boolean(questionText),
                  source: "user",
                })
              : (() => {
                  const threadKey = createSideQuestionThreadKey();
                  return {
                    threadKey,
                    scopeKey: sideQuestionStateScopeKey(submitTarget.scopeKey, threadKey),
                  };
                })();
            if (questionText) {
              void ctx.actions.submitSideQuestion(questionText, {
                hostId: submitTarget.hostId,
                scopeKey: opened.scopeKey,
                threadKey: opened.threadKey,
                isDraftNewSession: submitTarget.isDraftNewSession,
                agentId: submitTarget.agentId,
                workspaceCwd: submitTarget.workspaceCwd,
                draftProvider: submitTarget.draftProvider,
                draftAcpAgentId: submitTarget.draftAcpAgentId,
                draftModels: submitTarget.draftModels,
                forceFreshFork: true,
              });
            }
            return;
          }

          if (plan.kind === "fork") {
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              notifyToast(translateGlobal("composer.toastSessionRequiredFork"));
              return;
            }
            clearScopeDraft(submitTarget.scopeKey, true);
            void ctx.actions.forkAgent({
              hostId: submitTarget.hostId,
              sourceAgentId: submitTarget.agentId,
              worktree: Boolean(plan.fork_worktree),
              branch: plan.fork_branch ?? undefined,
              initialPrompt: plan.follow_up_prompt ?? undefined,
            });
            return;
          }

          if (plan.kind === "rewind") {
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              notifyToast(translateGlobal("composer.toastSessionRequiredRewind"));
              return;
            }
            const stageTurns =
              getState().stages[`${submitTarget.hostId}::${submitTarget.agentId}`]?.turns ?? [];
            if (stageTurns.length === 0) {
              notifyToast(translateGlobal("composer.toastRewindNoTurns"));
              return;
            }
            const steps = Math.max(1, Math.min(stageTurns.length, plan.rewind_steps ?? 1));
            const targetTurn = stageTurns[Math.max(0, stageTurns.length - steps)];
            if (!targetTurn) {
              notifyToast(translateGlobal("composer.toastRewindNoTurns"));
              return;
            }
            clearScopeDraft(submitTarget.scopeKey, true);
            if (isStillOnSubmitOriginNow()) {
              dispatchOpenStageRewindDialog({
                hostId: submitTarget.hostId,
                agentId: submitTarget.agentId,
                anchorSeq: targetTurn.anchor_seq,
              });
            }
            return;
          }

          if (plan.kind === "new_session") {
            clearScopeDraft(submitTarget.scopeKey, true);
            ctx.actions.startNewThreadDraft();
            return;
          }

          if (plan.kind === "copy_last_reply") {
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              notifyToast(translateGlobal("composer.toastSessionRequiredCopy"));
              return;
            }
            clearScopeDraft(submitTarget.scopeKey, true);
            void ctx.actions.openCopyCodeBlocksModal(submitTarget.hostId, submitTarget.agentId);
            return;
          }

          if (plan.kind === "loop_action") {
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              notifyToast(translateGlobal("composer.toastSessionRequiredLoop"));
              return;
            }
            const sub = plan.subaction ?? "create";
            const sessionLoops = (hostDetailNow?.schedules ?? []).filter(
              (sc) =>
                sc.kind === "heartbeat" &&
                sc.target.type === "existing_agent" &&
                sc.target.agent_id === submitTarget.agentId,
            );
            clearScopeDraft(submitTarget.scopeKey, true);
            if (sub === "create" && plan.cron_expr && plan.loop_prompt) {
              const label = plan.interval_label || plan.cron_expr;
              await orbitIpc.createSchedule({
                hostId: submitTarget.hostId,
                name: `Loop (${label})`,
                cronExpr: plan.cron_expr,
                prompt: plan.loop_prompt,
                target: { type: "existing_agent", agent_id: submitTarget.agentId },
                maxRuns: plan.max_runs ?? null,
              });
              await orbitIpc.refreshHost(submitTarget.hostId).catch(() => {});
              notifyToast(
                translateGlobal("composer.toastLoopStarted", { interval: label }),
              );
              return;
            }
            if (sub === "list") {
              ctx.actions.openAutomations();
              return;
            }
            if (sessionLoops.length === 0) {
              notifyToast(translateGlobal("composer.toastLoopNone"));
              return;
            }
            if (sub === "pause") {
              await Promise.all(
                sessionLoops.map((sc) =>
                  orbitIpc.pauseSchedule(submitTarget.hostId, sc.schedule_id),
                ),
              );
              notifyToast(translateGlobal("composer.toastLoopPaused"));
            } else if (sub === "resume") {
              await Promise.all(
                sessionLoops.map((sc) =>
                  orbitIpc.resumeSchedule(submitTarget.hostId, sc.schedule_id),
                ),
              );
              notifyToast(translateGlobal("composer.toastLoopResumed"));
            } else if (sub === "stop") {
              await Promise.all(
                sessionLoops.map((sc) =>
                  orbitIpc.deleteSchedule(submitTarget.hostId, sc.schedule_id),
                ),
              );
              notifyToast(translateGlobal("composer.toastLoopStopped"));
            }
            await orbitIpc.refreshHost(submitTarget.hostId).catch(() => {});
            return;
          }

          if (plan.kind === "monitor_action") {
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              notifyToast(translateGlobal("composer.toastSessionRequiredMonitor"));
              return;
            }
            const sub = plan.subaction ?? "create";
            clearScopeDraft(submitTarget.scopeKey, true);
            if (sub === "create" && plan.duration_secs && plan.monitor_note) {
              await orbitIpc.createConditionalTimer({
                hostId: submitTarget.hostId,
                agentId: submitTarget.agentId,
                durationSeconds: plan.duration_secs,
                prompt: plan.monitor_note,
                condition: { kind: "never" },
              });
              await orbitIpc.refreshHost(submitTarget.hostId).catch(() => {});
              notifyToast(
                translateGlobal("composer.toastMonitorStarted", {
                  duration: plan.interval_label || `${plan.duration_secs}s`,
                }),
              );
              return;
            }
            const armed = (hostDetailNow?.conditional_timers ?? []).filter(
              (tm) => tm.agent_id === submitTarget.agentId && tm.state === "armed",
            );
            if (armed.length === 0) {
              notifyToast(translateGlobal("composer.toastMonitorNone"));
              return;
            }
            await Promise.all(
              armed.map((tm) => orbitIpc.cancelConditionalTimer(submitTarget.hostId, tm.timer_id)),
            );
            await orbitIpc.refreshHost(submitTarget.hostId).catch(() => {});
            notifyToast(translateGlobal("composer.toastMonitorStopped"));
            return;
          }

          if (plan.kind === "open_panel") {
            const panel = plan.panel ?? "settings";
            if (panel === "export" && (submitTarget.isDraftNewSession || !submitTarget.agentId)) {
              notifyToast(translateGlobal("composer.toastSessionRequiredExport"));
              return;
            }
            clearScopeDraft(submitTarget.scopeKey, true);
            switch (panel) {
              case "diff":
                ctx.actions.toggleReviewTab(true);
                break;
              case "files":
                ctx.actions.openFilesExplorerTab({ activate: true });
                break;
              case "browser":
                ctx.actions.openBrowserTab(plan.browser_url || undefined);
                break;
              case "terminal":
                if (plan.terminal_command) {
                  void ctx.actions.runCommandInTerminal(plan.terminal_command, {
                    execute: true,
                    hostId: submitTarget.hostId,
                    cwd,
                  });
                } else {
                  ctx.actions.toggleTerminalTab();
                }
                break;
              case "export":
                if (submitTarget.agentId) {
                  ctx.actions.openExportDialog(submitTarget.hostId, submitTarget.agentId);
                }
                break;
              case "skills":
                ctx.actions.openSettings("skills");
                break;
              case "learn":
                dispatchSlashCommandDialog({
                  kind: "learn",
                  hostId: submitTarget.hostId,
                  cwd,
                  initialMarkdown: plan.argument_text.trim(),
                });
                break;
              case "mcp":
                ctx.actions.openSettings("mcp");
                break;
              case "doctor":
                dispatchSlashCommandDialog({
                  kind: "doctor",
                  hostId: submitTarget.hostId,
                });
                break;
              case "schedule":
                ctx.actions.openAutomations();
                break;
              case "arena":
                dispatchSlashCommandDialog({
                  kind: "arena",
                  hostId: submitTarget.hostId,
                  cwd,
                  initialPrompt: plan.argument_text.trim(),
                });
                break;
              case "context":
                if (submitTarget.agentId && !submitTarget.isDraftNewSession) {
                  dispatchSlashCommandDialog({
                    kind: "context",
                    hostId: submitTarget.hostId,
                    agentId: submitTarget.agentId,
                  });
                } else {
                  ctx.actions.openSettings("usage");
                }
                break;
              default:
                ctx.actions.openSettings();
                break;
            }
            return;
          }

          if (plan.kind === "compact") {
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              notifyToast(translateGlobal("composer.toastSessionRequiredCompact"));
              return;
            }
            const prevCompactDraft = getState().composerDrafts[submitTarget.scopeKey] ?? "";
            const prevCompactDirective = getState().slashDirectives[submitTarget.scopeKey] ?? null;
            clearScopeDraft(submitTarget.scopeKey, true);
            try {
              const activeAgent = hostDetailNow?.agents.find(
                (a) => a.agent_id === submitTarget.agentId,
              );
              const supportsServerQueue = Boolean(hostDetailNow?.host.supports_server_queue);
              const dispatchMode = resolvePromptDispatchMode(
                activeAgent,
                supportsServerQueue,
                isPersonalAgentCard(activeAgent) ? false : steerImmediately,
              );
              const compactWire = plan.focus ? `/compact ${plan.focus}` : "/compact";
              const compactBadge: PromptBadge = { kind: "slash", label: "/compact", path: null };
              if (dispatchMode === "enqueue_server") {
                const queueId = `q_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
                await orbitIpc.enqueuePrompt(
                  submitTarget.hostId,
                  submitTarget.agentId,
                  compactWire,
                  {
                    displayPrompt: plan.focus ?? "",
                    badges: [compactBadge],
                    queueId,
                  },
                );
                if (plan.follow_up_prompt) {
                  await orbitIpc.enqueuePrompt(
                    submitTarget.hostId,
                    submitTarget.agentId,
                    plan.follow_up_prompt,
                    {
                      displayPrompt: plan.follow_up_prompt,
                      badges: [],
                      queueId: `q_${Date.now()}_${Math.random().toString(36).slice(2, 8)}_f`,
                    },
                  );
                }
              } else if (dispatchMode === "enqueue_local") {
                const nextItems: QueuedPromptItem[] = [
                  {
                    id: `q_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
                    wirePrompt: compactWire,
                    displayText: plan.focus ?? "",
                    badges: [compactBadge],
                    slashDirective: "compact",
                    contexts: [],
                    pastes: [],
                    quotes: [],
                  },
                ];
                if (plan.follow_up_prompt) {
                  nextItems.push({
                    id: `q_${Date.now()}_${Math.random().toString(36).slice(2, 6)}_f`,
                    wirePrompt: plan.follow_up_prompt,
                    displayText: plan.follow_up_prompt,
                    badges: [],
                    slashDirective: null,
                    contexts: [],
                    pastes: [],
                    quotes: [],
                  });
                }
                setState((s) => ({
                  ...s,
                  queuedPrompts: {
                    ...s.queuedPrompts,
                    [submitTarget.scopeKey]: [
                      ...(s.queuedPrompts[submitTarget.scopeKey] ?? []),
                      ...nextItems,
                    ],
                  },
                }));
              } else if (supportsCommandKernelV2 || (!plan.focus && !plan.follow_up_prompt)) {
                await orbitIpc.compactAgentContext(submitTarget.hostId, submitTarget.agentId, {
                  focus: plan.focus,
                  followUpPrompt: plan.follow_up_prompt,
                });
                notifyToast(translateGlobal("composer.toastCompacting"));
              } else {
                await orbitIpc.sendPrompt(
                  submitTarget.hostId,
                  submitTarget.agentId,
                  compactWire,
                  {
                    displayPrompt: plan.focus ?? "",
                    badges: [compactBadge],
                    ...(dispatchMode === "steer" ? { activeTurnBehavior: "steer" } : {}),
                  },
                );
                if (plan.follow_up_prompt) {
                  await orbitIpc.enqueuePrompt(
                    submitTarget.hostId,
                    submitTarget.agentId,
                    plan.follow_up_prompt,
                    { displayPrompt: plan.follow_up_prompt, badges: [] },
                  );
                }
              }
            } catch (err) {
              setState((s) => ({
                ...s,
                composerDrafts: {
                  ...s.composerDrafts,
                  [submitTarget.scopeKey]: mergeRestoredDraftText(
                    prevCompactDraft,
                    s.composerDrafts[submitTarget.scopeKey] ?? "",
                  ),
                },
                slashDirectives: {
                  ...s.slashDirectives,
                  [submitTarget.scopeKey]:
                    s.slashDirectives[submitTarget.scopeKey] ?? prevCompactDirective,
                },
              }));
              draftPersistence.flushNow();
              notifyToast(formatSubmitErrorToast(err));
            }
            return;
          }

          if (plan.kind === "restart_runtime") {
            if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
              notifyToast(translateGlobal("composer.toastSessionRequiredRestart"));
              return;
            }
            clearScopeDraft(submitTarget.scopeKey, true);
            try {
              await orbitIpc.restartAgentRuntime(submitTarget.hostId, submitTarget.agentId);
              notifyToast(translateGlobal("composer.toastRuntimeRestarted"));
            } catch (err) {
              notifyToast(formatSubmitErrorToast(err));
            }
            return;
          }

          if (plan.kind === "send_prompt") {
            resolvedCommandInvocation = supportsCommandKernelV2
              ? (plan.command_invocation ?? null)
              : null;
            effectiveModeOverride = plan.effective_mode_override ?? null;
            forceQueueIfBusyNonPlan = Boolean(plan.force_queue_if_busy_non_plan);
            resolvedLeadingCommand = plan.leading_command ?? null;
            // Fallback for older pre-v2 daemons without server-side `SlashCommandInvocation` expansion
            let wireFromPlan = plan.wire_prompt;
            if (!supportsCommandKernelV2) {
              const legacyMatch = /^\/(?:cmd:)?([a-z0-9][a-z0-9_:-]{0,63})(?:\s+([\s\S]*))?$/i.exec(
                slashRawText.trimStart(),
              );
              if (legacyMatch) {
                const legacySlug = legacyMatch[1].toLowerCase();
                const legacyArgs = (legacyMatch[2] ?? "").trim();
                const matchedLegacyCmd = hostSkills.find(
                  (s) => s.is_command && s.enabled && s.slug.toLowerCase() === legacySlug,
                );
                if (matchedLegacyCmd) {
                  const scopedCwd = cwd && cwd !== "~" ? cwd : null;
                  const cmdContent = await orbitIpc.readManagedSkill(
                    submitTarget.hostId,
                    matchedLegacyCmd.id,
                    scopedCwd,
                  );
                  const expanded = expandClaudeCommandArguments(cmdContent.content, legacyArgs);
                  if (expanded) {
                    const ctxIdx = wireFromPlan.indexOf("<ATTACHED_CONTEXT>");
                    const attachedTail = ctxIdx >= 0 ? wireFromPlan.slice(ctxIdx) : "";
                    wireFromPlan = attachedTail ? `${expanded}\n\n${attachedTail}` : expanded;
                    customCommandDisplayText = legacyArgs;
                  }
                }
              }
            }
            const inferredDirective: SlashDirective | null =
              storedDirective ??
              (plan.leading_command === "/goal"
                ? "goal"
                : plan.leading_command === "/plan"
                  ? "plan"
                  : plan.leading_command === "/review"
                    ? "review"
                    : null);
            composed = {
              wire_prompt: wireFromPlan,
              display_prompt: plan.display_prompt,
              badges: plan.badges,
              effective_directive: inferredDirective,
              is_compact: false,
              is_btw: false,
              btw_question: null,
              is_fork: false,
              fork_worktree: false,
              fork_branch: null,
              fork_prompt: null,
              fast_mode_action: null,
              is_empty:
                !wireFromPlan.trim() &&
                !plan.display_prompt.trim() &&
                plan.badges.length === 0 &&
                !plan.command_invocation,
            };
          } else {
            composed = await orbitIpc.composePrompt({
              provider: providerForCompose,
              raw_text: rawDraft,
              explicit_directive: storedDirective,
              host_id: submitTarget.hostId,
              cwd,
              contexts: contextInputs,
              quotes: mappedQuotes,
              pastes: mappedPastes,
            });
          }
        } else {
          composed = await orbitIpc.composePrompt({
            provider: providerForCompose,
            raw_text: rawDraft,
            explicit_directive: storedDirective,
            host_id: submitTarget.hostId,
            cwd,
            contexts: contextInputs,
            quotes: mappedQuotes,
            pastes: mappedPastes,
          });
        }
      } catch (err) {
        notifyToast(formatSubmitErrorToast(err));
        return;
      }

      const skillContexts = mergedContexts.filter(
        (c): c is Extract<ContextMentionItem, { kind: "skill" }> => c.kind === "skill",
      );
      const nonSkillContexts = mergedContexts.filter((c) => c.kind !== "skill");

      const isStillOnSubmitOrigin = () =>
        getState().selectedHostId === submitTarget.hostId &&
        (getState().isDraftNewSession || !getState().selectedAgentId) ===
          submitTarget.isDraftNewSession &&
        (submitTarget.isDraftNewSession || getState().selectedAgentId === submitTarget.agentId);

      if (composed.is_fork) {
        if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
          notifyToast(translateGlobal("composer.toastSessionRequiredFork"));
          return;
        }
        clearScopeDraft(submitTarget.scopeKey, true);
        void ctx.actions.forkAgent({
          hostId: submitTarget.hostId,
          sourceAgentId: submitTarget.agentId,
          worktree: Boolean(composed.fork_worktree),
          branch: composed.fork_branch ?? undefined,
          initialPrompt: composed.fork_prompt ?? undefined,
        });
        return;
      }

      if (composed.fast_mode_action) {
        clearScopeDraft(submitTarget.scopeKey, true);
        if (isStillOnSubmitOrigin()) ctx.actions.toggleActiveFastMode(composed.fast_mode_action);
        return;
      }

      if (composed.is_btw) {
        clearScopeDraft(submitTarget.scopeKey);
        const questionText = composed.btw_question?.trim() ?? "";
        const opened = isStillOnSubmitOrigin()
          ? ctx.actions.openSideQuestionTab({
              newThread: true,
              title: formatSideQuestionTabTitle(questionText),
              skipWarm: Boolean(questionText),
              source: "user",
            })
          : (() => {
              const threadKey = createSideQuestionThreadKey();
              return {
                threadKey,
                scopeKey: sideQuestionStateScopeKey(submitTarget.scopeKey, threadKey),
              };
            })();
        if (questionText) {
          void ctx.actions.submitSideQuestion(questionText, {
            hostId: submitTarget.hostId,
            scopeKey: opened.scopeKey,
            threadKey: opened.threadKey,
            isDraftNewSession: submitTarget.isDraftNewSession,
            agentId: submitTarget.agentId,
            workspaceCwd: submitTarget.workspaceCwd,
            draftProvider: submitTarget.draftProvider,
            draftAcpAgentId: submitTarget.draftAcpAgentId,
            draftModels: submitTarget.draftModels,
            forceFreshFork: true,
          });
        }
        return;
      }

      if (composed.is_compact) {
        if (submitTarget.isDraftNewSession || !submitTarget.agentId) {
          notifyToast(translateGlobal("composer.toastSessionRequiredCompact"));
          return;
        }
        const prevCompactDraft = getState().composerDrafts[submitTarget.scopeKey] ?? "";
        const prevCompactDirective = getState().slashDirectives[submitTarget.scopeKey] ?? null;
        clearScopeDraft(submitTarget.scopeKey, true);
        try {
          const detail = getState().hostDetails[submitTarget.hostId];
          const activeAgent = detail?.agents.find((a) => a.agent_id === submitTarget.agentId);
          const supportsServerQueue = Boolean(detail?.host.supports_server_queue);
          const dispatchMode = resolvePromptDispatchMode(
            activeAgent,
            supportsServerQueue,
            isPersonalAgentCard(activeAgent) ? false : steerImmediately,
          );
          if (dispatchMode === "enqueue_server") {
            const queueId = `q_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
            await orbitIpc.enqueuePrompt(
              submitTarget.hostId,
              submitTarget.agentId,
              composed.wire_prompt,
              {
                displayPrompt: composed.display_prompt,
                badges: composed.badges,
                queueId,
              },
            );
          } else if (dispatchMode === "enqueue_local") {
            const queuedItem: QueuedPromptItem = {
              id: `q_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
              wirePrompt: composed.wire_prompt,
              displayText: composed.display_prompt,
              badges: composed.badges,
              slashDirective: "compact",
              contexts: [],
              pastes: [],
              quotes: [],
            };
            setState((s) => ({
              ...s,
              queuedPrompts: {
                ...s.queuedPrompts,
                [submitTarget.scopeKey]: [
                  ...(s.queuedPrompts[submitTarget.scopeKey] ?? []),
                  queuedItem,
                ],
              },
            }));
          } else {
            await orbitIpc.sendPrompt(
              submitTarget.hostId,
              submitTarget.agentId,
              composed.wire_prompt,
              {
                displayPrompt: composed.display_prompt,
                badges: composed.badges,
                ...(dispatchMode === "steer" ? { activeTurnBehavior: "steer" } : {}),
              },
            );
          }
        } catch (err) {
          setState((s) => ({
            ...s,
            composerDrafts: {
              ...s.composerDrafts,
              [submitTarget.scopeKey]: mergeRestoredDraftText(
                prevCompactDraft,
                s.composerDrafts[submitTarget.scopeKey] ?? "",
              ),
            },
            slashDirectives: {
              ...s.slashDirectives,
              [submitTarget.scopeKey]: s.slashDirectives[submitTarget.scopeKey] ?? prevCompactDirective,
            },
          }));
          draftPersistence.flushNow();
          notifyToast(formatSubmitErrorToast(err));
        }
        return;
      }

      if (composed.is_empty && skillContexts.length === 0) {
        return;
      }

      // Perform upfront validation BEFORE revoking preview URLs or clearing any draft state.
      const isCreatingNewAgent = submitTarget.isDraftNewSession || !submitTarget.agentId;
      const hostDetailForCreate = isCreatingNewAgent
        ? getState().hostDetails[submitTarget.hostId]
        : undefined;
      const installedProviders = hostDetailForCreate?.host.available_providers ?? [];
      const installedAcpList = (hostDetailForCreate?.acp_agents ?? []).filter(
        (a) => a.installed && a.spec.enabled,
      );
      if (
        isCreatingNewAgent &&
        hostDetailForCreate &&
        installedProviders.length === 0 &&
        installedAcpList.length === 0
      ) {
        ctx.actions.showToast(translateGlobal("composer.toastNoAgentCli"));
        return;
      }

      const effectiveDirective = composed.effective_directive;
      const cleanUserText =
        customCommandDisplayText !== null ? customCommandDisplayText : composed.display_prompt;
      const isGoalPrompt = effectiveDirective === "goal";
      const goalObjective = cleanUserText.trim();
      if (isGoalPrompt && !goalObjective) {
        notifyToast(translateGlobal("composer.toastGoalObjectiveRequired"));
        ctx.actions.focusComposer();
        return;
      }
      // Codex-style replacement confirmation when an existing session already has an active goal:
      // confirm BEFORE clearing draft or revoking attachment previews so cancel preserves everything.
      const existingGoalForSession =
        isGoalPrompt && !isCreatingNewAgent && submitTarget.agentId
          ? selectActiveGoalForAgent(getState().hostDetails[submitTarget.hostId], submitTarget.agentId)
          : null;
      if (existingGoalForSession && !options?.replaceExistingGoalConfirmed) {
        ctx.actions.openGoalReplaceConfirm({
          hostId: submitTarget.hostId,
          agentId: submitTarget.agentId!,
          currentGoal: existingGoalForSession,
          newObjective: goalObjective,
          onConfirm: async () => {
            if (submittingComposerScopes.has(key)) return;
            submittingComposerScopes.add(key);
            try {
              await ctx.actions._submitComposerUnlocked(
                hostId,
                key,
                steerImmediately,
                rawDraft,
                storedDirective,
                { replaceExistingGoalConfirmed: true },
              );
            } finally {
              submittingComposerScopes.delete(key);
            }
          },
        });
        return;
      }
      const imagePathQueueByLabel = new Map<string, string[]>();
      const filePathQueueByLabel = new Map<string, string[]>();
      const sentImages: SentImagePreviewMeta[] = [];
      const targetAgentId = submitTarget.agentId;
      const pendingRevokeUrls = new Set<string>();
      for (const ctx of nonSkillContexts) {
        if (ctx.kind === "image") {
          if (ctx.path && ctx.previewUrl) {
            seedPromptImagePreview(submitTarget.hostId, ctx.path, ctx.previewUrl, true);
          } else if (ctx.previewUrl?.startsWith("blob:")) {
            pendingRevokeUrls.add(ctx.previewUrl);
          }
          const cachedEntry = ctx.path ? getCachedPromptImage(submitTarget.hostId, ctx.path) : null;
          const safePreviewUrl =
            ctx.previewUrl && !pendingRevokeUrls.has(ctx.previewUrl) ? ctx.previewUrl : null;
          const cachedPreview =
            safePreviewUrl || (cachedEntry?.status === "ready" ? cachedEntry.url : null);
          sentImages.push({
            label: ctx.filename,
            path: ctx.path || null,
            previewUrl: cachedPreview,
          });
          if (ctx.path) {
            const queue = imagePathQueueByLabel.get(ctx.filename);
            if (queue) queue.push(ctx.path);
            else imagePathQueueByLabel.set(ctx.filename, [ctx.path]);
          }
        } else if (ctx.kind === "file") {
          if (ctx.previewUrl?.startsWith("blob:")) {
            pendingRevokeUrls.add(ctx.previewUrl);
          }
          if (ctx.path) {
            const label = ctx.filename || basenameFromPath(ctx.path);
            const queue = filePathQueueByLabel.get(label);
            if (queue) queue.push(ctx.path);
            else filePathQueueByLabel.set(label, [ctx.path]);
          }
        }
      }
      const badges: PromptBadge[] = [
        ...(customCommandBadge ? [customCommandBadge] : []),
        ...composed.badges.map((b) => {
          if (b.path) return b;
          if (b.kind === "image") {
            const fallbackPath = imagePathQueueByLabel.get(b.label)?.shift();
            if (fallbackPath) return { ...b, path: fallbackPath };
          } else if (
            b.kind === "file" ||
            b.kind === "pdf" ||
            b.kind === "audio" ||
            b.kind === "video"
          ) {
            const fallbackPath = filePathQueueByLabel.get(b.label)?.shift();
            if (fallbackPath) return { ...b, path: fallbackPath };
          }
          return b;
        }),
      ];
      const hostSkillsForAttachments =
        getState().hostDetails[submitTarget.hostId]?.managed_skills ?? [];
      const attachedServerSkillIds: string[] = [];
      const unmappedSkillContexts: Array<Extract<ContextMentionItem, { kind: "skill" }>> = [];
      for (const sk of skillContexts) {
        const matchedSkill = supportsCommandKernelV2
          ? hostSkillsForAttachments.find(
              (s) => s.enabled && !s.is_command && s.slug.toLowerCase() === sk.slug.toLowerCase(),
            )
          : undefined;
        if (matchedSkill) {
          if (!attachedServerSkillIds.includes(matchedSkill.id)) {
            attachedServerSkillIds.push(matchedSkill.id);
          }
        } else {
          unmappedSkillContexts.push(sk);
        }
      }
      if (attachedServerSkillIds.length > 0) {
        const existingSkillIds = resolvedCommandInvocation?.skill_ids ?? [];
        const mergedSkillIds = Array.from(
          new Set([...existingSkillIds, ...attachedServerSkillIds]),
        );
        resolvedCommandInvocation = resolvedCommandInvocation
          ? { ...resolvedCommandInvocation, skill_ids: mergedSkillIds }
          : {
              command_skill_id: null,
              command_args: "",
              skill_ids: mergedSkillIds,
              review_scope: null,
            };
      }
      const existingBadgeKeys = new Set(badges.map((b) => `${b.kind}:${b.label.toLowerCase()}`));
      for (const sk of skillContexts) {
        const keyLower = `skill:/${sk.slug.toLowerCase()}`;
        if (!existingBadgeKeys.has(keyLower)) {
          existingBadgeKeys.add(keyLower);
          badges.push({ kind: "skill", label: `/${sk.slug}`, path: null });
        }
      }
      const skillPrefix =
        unmappedSkillContexts.length > 0
          ? unmappedSkillContexts
              .map((sk) => `Use skill /${sk.slug} (${sk.label}).`)
              .join("\n")
          : "";
      const assembledWirePrompt = skillPrefix
        ? composed.wire_prompt
          ? `${skillPrefix}\n\n${composed.wire_prompt}`
          : skillPrefix
        : composed.wire_prompt;

      // Snapshot all cleared per-scope slices BEFORE clearing them so any downstream failure
      // can restore the user's draft, mentions, attachments, pastes, and quotes without data loss.
      const draftSnapshot = captureComposerDraftSnapshot(submitTarget.scopeKey);

      setState(
        (s) => ({
          ...s,
          composerDrafts: { ...s.composerDrafts, [submitTarget.scopeKey]: "" },
          slashDirectives: { ...s.slashDirectives, [submitTarget.scopeKey]: null },
          inlineMentions: { ...s.inlineMentions, [submitTarget.scopeKey]: [] },
          contextItems: { ...s.contextItems, [submitTarget.scopeKey]: [] },
          pastedAttachments: { ...s.pastedAttachments, [submitTarget.scopeKey]: [] },
          diffQuotes: { ...s.diffQuotes, [submitTarget.scopeKey]: [] },
        }),
        true,
      );
      draftPersistence.flushNow();
      publishComposerDraftForScope(submitTarget.scopeKey, "", true);

      const commitSubmissionSuccess = () => {
        if (sentImages.length > 0) {
          recordRecentSentTurnImages(submitTarget.hostId, targetAgentId, cleanUserText, sentImages);
        }
        for (const url of pendingRevokeUrls) {
          URL.revokeObjectURL(url);
        }
        setState((s) => {
          const nextHistory =
            cleanUserText && s.promptHistory[s.promptHistory.length - 1] !== cleanUserText
              ? [...s.promptHistory.slice(-29), cleanUserText]
              : s.promptHistory;
          const shouldClearPreview =
            Boolean(s.mediaPreviewTarget?.localUrl) &&
            pendingRevokeUrls.has(s.mediaPreviewTarget!.localUrl!);
          if (nextHistory === s.promptHistory && !shouldClearPreview) {
            return s;
          }
          return {
            ...s,
            promptHistory: nextHistory,
            mediaPreviewTarget: shouldClearPreview ? null : s.mediaPreviewTarget,
          };
        }, true);
      };

      try {
        if (isCreatingNewAgent) {
          const effectiveProvider = resolveAvailableDraftProvider(
            hostDetailForCreate,
            submitTarget.draftProvider,
          );
          const effectiveAcpAgentId =
            effectiveProvider === "acp"
              ? submitTarget.draftAcpAgentId &&
                installedAcpList.some((a) => a.spec.id === submitTarget.draftAcpAgentId)
                ? submitTarget.draftAcpAgentId
                : (installedAcpList[0]?.spec.id ?? submitTarget.draftAcpAgentId)
              : null;

          const branchSeed =
            cleanUserText ||
            (effectiveDirective === "review"
              ? "code-review"
              : effectiveDirective === "plan"
                ? "plan"
                : badges[0]?.label ?? "task");

          const selectedCwd = submitTarget.workspaceCwd;
          const gitCacheKey = `${submitTarget.hostId}::${selectedCwd}`;
          const cachedInspection =
            getState().gitReposCache[gitCacheKey] ??
            hostDetailForCreate?.git_repos_by_cwd?.[selectedCwd] ??
            null;
          const sidebarProj = getState().sidebarView?.projects.find(
            (p) =>
              p.host_id === submitTarget.hostId &&
              matchesProjectDirectory(p.directories, selectedCwd),
          );
          const discoveredProj = hostDetailForCreate?.discovered_projects.find(
            (p) => p.path === selectedCwd,
          );
          const isDirectGitRepo =
            cachedInspection?.is_git_repo ??
            sidebarProj?.is_git_repo ??
            discoveredProj?.is_git_repo ??
            false;
          const nestedRepos =
            cachedInspection?.nested_git_repos ??
            sidebarProj?.nested_git_repos ??
            discoveredProj?.nested_git_repos ??
            [];
          const chosenNestedRepo = submitTarget.draftWorktreeRepoPath
            ? nestedRepos.find((r) => r.path === submitTarget.draftWorktreeRepoPath)?.path ??
              submitTarget.draftWorktreeRepoPath
            : null;

          let effectiveCwd = selectedCwd;
          let effectiveExtraDirs: string[] = [];
          let worktreeBranch: string | null = null;
          if (submitTarget.draftUseWorktree) {
            const canUseWorktree = isDirectGitRepo || Boolean(chosenNestedRepo);
            if (canUseWorktree) {
              const manual = submitTarget.draftWorktreeBranch.trim();
              if (manual) {
                worktreeBranch = manual;
              } else if (
                submitTarget.worktreeBranchPrefix.trim() &&
                submitTarget.worktreeBranchPrefix.trim() !== "auto"
              ) {
                worktreeBranch = slugifyPrefixedBranch(submitTarget.worktreeBranchPrefix, branchSeed);
              } else {
                worktreeBranch = "auto";
              }
              if (!isDirectGitRepo && chosenNestedRepo) {
                effectiveCwd = chosenNestedRepo;
                const parentDirs = new Set<string>([
                  selectedCwd,
                  ...(sidebarProj?.directories ?? []),
                ]);
                parentDirs.delete(chosenNestedRepo);
                parentDirs.delete("~");
                effectiveExtraDirs = Array.from(parentDirs).filter(Boolean);
              }
            }
          }
          const explicitDraftModel = submitTarget.draftModels[effectiveProvider] ?? null;
          const resolvedSel = await orbitIpc
            .resolveModelSelection({
              host_id: submitTarget.hostId,
              provider: effectiveProvider,
              desired_model: explicitDraftModel,
              desired_effort: submitTarget.draftEffort,
            })
            .catch(() => null);
          const cat = getCatalogForProvider(
            hostDetailForCreate?.provider_catalogs,
            effectiveProvider,
          );
          const spec = resolveActiveModelSpec(cat, explicitDraftModel);
          const resolvedModel =
            effectiveProvider === "acp"
              ? explicitDraftModel
              : (resolvedSel?.selected_model_id ?? explicitDraftModel ?? spec?.id ?? null);
          const resolvedEffort =
            effectiveProvider === "acp"
              ? null
              : resolvedSel !== null
                ? resolvedSel.selected_effort
                : resolveSupportedEffortForModel(
                    spec,
                    submitTarget.draftEffort,
                    cat.configured_default_effort,
                  );
          const supportsFast =
            effectiveProvider === "acp" || effectiveProvider === "antigravity"
              ? false
              : (resolvedSel?.supports_fast_mode ?? modelSupportsFastMode(effectiveProvider, spec));

          const stillOnOriginDraft =
            getState().selectedHostId === submitTarget.hostId &&
            getState().isDraftNewSession &&
            (getState().selectedWorkspaceCwd || "~") === submitTarget.workspaceCwd;
          let localPendingRef: PendingDraftCreateState | null = null;
          if (stillOnOriginDraft) {
            localPendingRef = {
              hostId: submitTarget.hostId,
              optimisticAgentId: null,
              startedAt: Date.now(),
            };
            ctx.setPendingDraftCreate(localPendingRef);
          }
          const draftAccountKey = `${submitTarget.hostId}::${effectiveProvider}`;
          const rawDraftAccountSlot =
            effectiveProvider === "acp"
              ? null
              : (submitTarget.draftAccountSlots[draftAccountKey] ?? null);
          const knownHostSlots = hostDetailForCreate?.account_slots ?? [];
          const isValidSlotId = (slotId: string | null): slotId is string =>
            Boolean(
              slotId &&
                (knownHostSlots.length === 0 ||
                  knownHostSlots.some(
                    (s) =>
                      s.provider === effectiveProvider &&
                      s.slot_id === slotId &&
                      s.auth_state !== "unauthenticated" &&
                      s.auth_state !== "auth_required",
                  )),
            );
          const explicitDraftAccountSlot = isValidSlotId(rawDraftAccountSlot)
            ? rawDraftAccountSlot
            : null;
          const rawProjectAccountSlot =
            effectiveProvider === "acp"
              ? null
              : resolveProjectAccountSlotId(
                  submitTarget.projectAccountSlots,
                  submitTarget.hostId,
                  effectiveCwd,
                  effectiveProvider,
                );
          const validProjectAccountSlot = isValidSlotId(rawProjectAccountSlot)
            ? rawProjectAccountSlot
            : null;
          const providerSlotsForCreate = knownHostSlots.filter(
            (s) => s.provider === effectiveProvider,
          );
          const resolvedDraftSelection =
            effectiveProvider === "acp"
              ? null
              : providerSlotsForCreate.length > 0
                ? resolveEffectiveDraftAccount({
                    draftOverrideSlotId: explicitDraftAccountSlot,
                    projectPinnedSlotId: validProjectAccountSlot,
                    slotsForProvider: providerSlotsForCreate,
                    quotas: hostDetailForCreate?.quotas ?? [],
                    newSessionStrategy:
                      hostDetailForCreate?.account_failover_policy?.new_session_strategy ??
                      "default_slot",
                    slotRoles: hostDetailForCreate?.account_failover_policy?.slot_roles,
                    model: resolvedModel,
                  })
                : null;
          const resolvedCreateAccountSlot =
            resolvedDraftSelection !== null
              ? resolvedDraftSelection.explicitRequestSlotId
              : (explicitDraftAccountSlot ?? validProjectAccountSlot);
          if (rawDraftAccountSlot && !explicitDraftAccountSlot) {
            setState((s) => {
              if ((s.draftAccountSlots[draftAccountKey] ?? null) !== rawDraftAccountSlot) {
                return s;
              }
              const next = { ...s.draftAccountSlots };
              delete next[draftAccountKey];
              return { ...s, draftAccountSlots: next };
            });
          }
          let optimisticId: string | undefined;
          try {
            optimisticId = await orbitIpc.createAgent({
              hostId: submitTarget.hostId,
              cwd: effectiveCwd,
              extraDirs: effectiveExtraDirs,
              provider: effectiveProvider,
              acpAgentId: effectiveAcpAgentId,
              model: resolvedModel,
              effort: resolvedEffort,
              fastMode: Boolean(submitTarget.draftFastMode && supportsFast),
              mode:
                !supportsCommandKernelV2 && effectiveModeOverride
                  ? effectiveModeOverride
                  : submitTarget.draftMode,
              initialPrompt: assembledWirePrompt,
              initialDisplayPrompt: cleanUserText,
              initialBadges: badges,
              worktreeBranch,
              profileId: submitTarget.draftProfileId,
              workspaceId: submitTarget.draftWorkspaceId,
              accountSlotId: resolvedCreateAccountSlot,
              commandInvocation: supportsCommandKernelV2 ? resolvedCommandInvocation : null,
            });
          } catch (err) {
            if (localPendingRef && ctx.getPendingDraftCreate() === localPendingRef) {
              ctx.setPendingDraftCreate(null);
            }
            throw err;
          }
          commitSubmissionSuccess();
          if (explicitDraftAccountSlot) {
            setState((s) => {
              if ((s.draftAccountSlots[draftAccountKey] ?? null) !== explicitDraftAccountSlot) {
                return s;
              }
              const next = { ...s.draftAccountSlots };
              delete next[draftAccountKey];
              return { ...s, draftAccountSlots: next };
            });
          }
          if (submitTarget.draftUseWorktreeOverride !== null) {
            setState((s) =>
              s.draftUseWorktreeOverride === submitTarget.draftUseWorktreeOverride
                ? { ...s, draftUseWorktreeOverride: null, draftWorktreeRepoPath: null }
                : s,
            );
          }
          const stillOnOriginDraftAfterCreate =
            getState().selectedHostId === submitTarget.hostId &&
            getState().isDraftNewSession &&
            (getState().selectedWorkspaceCwd || "~") === submitTarget.workspaceCwd;
          if (
            optimisticId &&
            stillOnOriginDraftAfterCreate &&
            localPendingRef &&
            ctx.getPendingDraftCreate() === localPendingRef
          ) {
            ctx.setPendingDraftCreate({
              hostId: submitTarget.hostId,
              optimisticAgentId: optimisticId,
              startedAt: Date.now(),
            });
          }
          if (stillOnOriginDraftAfterCreate) {
            setState((s) => ({
              ...s,
              draftProvider: effectiveProvider,
              draftUseWorktreeOverride: null,
              draftWorktreeBranch: "",
              draftWorktreeRepoPath: null,
              draftWorkspaceId: null,
            }));
          }
          return;
        }

        const agentId = submitTarget.agentId!;
        const detail = getState().hostDetails[submitTarget.hostId];
        const activeAgent = detail?.agents.find((a) => a.agent_id === agentId);
        const supportsServerQueue = Boolean(detail?.host.supports_server_queue);
        const isPersonalAgentTarget = isPersonalAgentCard(activeAgent);
        const shouldForceQueuePlan =
          forceQueueIfBusyNonPlan && activeAgent?.mode !== "plan";
        // Personal Agent follow-ups and `/plan` on busy non-Plan sessions always queue
        // non-destructively so running turns never receive an unlocked `/plan` steer.
        const dispatchMode = resolvePromptDispatchMode(
          activeAgent,
          supportsServerQueue,
          isPersonalAgentTarget || shouldForceQueuePlan ? false : steerImmediately,
        );

        // On CommandKernel v2 daemons, `SendPrompt` / `EnqueuePrompt` activate `/goal` at the
        // exact turn-start boundary (preventing queued `/goal` from hijacking an in-flight turn),
        // so client-side `startGoalRun` is only needed when replacing an existing goal or talking
        // to an older pre-v2 daemon.
        if (
          isGoalPrompt &&
          (Boolean(existingGoalForSession) ||
            !supportsCommandKernelV2 ||
            resolvedLeadingCommand !== "/goal")
        ) {
          const started = await ctx.actions.startGoalRun({
            hostId: submitTarget.hostId,
            agentId,
            objective: goalObjective,
            replaceExisting: Boolean(existingGoalForSession),
            dispatchInitialPrompt: false,
            silentToast: true,
          });
          if (!started) {
            restoreComposerDraftSnapshot(submitTarget.scopeKey, draftSnapshot);
            return;
          }
        }

        if (dispatchMode !== "send_idle") {
          if (dispatchMode === "steer") {
            await orbitIpc.sendPrompt(submitTarget.hostId, agentId, assembledWirePrompt, {
              displayPrompt: cleanUserText,
              badges,
              activeTurnBehavior: "steer",
              commandInvocation: resolvedCommandInvocation,
            });
            commitSubmissionSuccess();
          } else if (dispatchMode === "enqueue_server") {
            const queuedContexts = stripPendingPreviewUrls(mergedContexts, pendingRevokeUrls);
            const queueId = `q_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
            rememberLocalQueuedDraftExtras(queueId, {
              slashDirective: effectiveDirective,
              contexts: queuedContexts,
              pastes,
              quotes,
            });
            try {
              await orbitIpc.enqueuePrompt(submitTarget.hostId, agentId, assembledWirePrompt, {
                displayPrompt: cleanUserText,
                badges,
                queueId,
                commandInvocation: supportsCommandKernelV2 ? resolvedCommandInvocation : null,
              });
            } catch (err) {
              localQueuedDraftExtras.delete(queueId);
              throw err;
            }
            commitSubmissionSuccess();
          } else {
            const queuedItem: QueuedPromptItem = {
              id: `q_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
              wirePrompt: assembledWirePrompt,
              displayText: cleanUserText,
              badges,
              slashDirective: effectiveDirective,
              commandInvocation: supportsCommandKernelV2 ? resolvedCommandInvocation : null,
              contexts: stripPendingPreviewUrls(mergedContexts, pendingRevokeUrls),
              pastes,
              quotes,
            };
            setState((s) => ({
              ...s,
              queuedPrompts: {
                ...s.queuedPrompts,
                [submitTarget.scopeKey]: [...(s.queuedPrompts[submitTarget.scopeKey] ?? []), queuedItem],
              },
            }));
            commitSubmissionSuccess();
          }
          return;
        }

        setState((s) =>
          s.selectedHostId === submitTarget.hostId &&
          !s.isDraftNewSession &&
          s.selectedAgentId === agentId
            ? { ...s, sessionScrollNonce: s.sessionScrollNonce + 1 }
            : s,
        );
        await orbitIpc.sendPrompt(submitTarget.hostId, agentId, assembledWirePrompt, {
          displayPrompt: cleanUserText,
          badges,
          commandInvocation: resolvedCommandInvocation,
        });
        commitSubmissionSuccess();
      } catch (err) {
        restoreComposerDraftSnapshot(submitTarget.scopeKey, draftSnapshot);
        notifyToast(formatSubmitErrorToast(err));
      }
    },


    async removeQueuedPrompt(index: number, queueId?: string): Promise<void> {
      const hostId = getState().selectedHostId;
      const agentId = getState().selectedAgentId;
      const detail = hostId ? getState().hostDetails[hostId] : undefined;
      if (hostId && agentId && detail?.host.supports_server_queue && queueId) {
        const opKey = `${hostId}::${agentId}::${queueId}`;
        if (inflightQueueOps.has(opKey)) return;
        inflightQueueOps.add(opKey);
        try {
          await orbitIpc.removeQueuedPrompt(hostId, agentId, queueId);
          localQueuedDraftExtras.delete(queueId);
        } catch (err) {
          notifyToast(formatSubmitErrorToast(err));
        } finally {
          inflightQueueOps.delete(opKey);
        }
        return;
      }

      const key = composerScopeKey(getState());
      setState((s) => ({
        ...s,
        queuedPrompts: {
          ...s.queuedPrompts,
          [key]: (s.queuedPrompts[key] ?? []).filter((_, idx) => idx !== index),
        },
      }));
    },


    async popQueuedToDraft(index: number, queueId?: string): Promise<void> {
      const key = composerScopeKey(getState());
      const hostId = getState().selectedHostId;
      const agentId = getState().selectedAgentId;
      const detail = hostId ? getState().hostDetails[hostId] : undefined;

      const appendToDraft = (opts: {
        displayText: string;
        slashDirective?: SlashDirective | null;
        contexts: ContextMentionItem[];
        pastes: PastedAttachment[];
        quotes: DiffQuoteSnippet[];
        nextLocalQueue?: QueuedPromptItem[];
      }) => {
        setState((s) => ({
          ...s,
          composerDrafts: {
            ...s.composerDrafts,
            [key]:
              s.composerDrafts[key] && opts.displayText
                ? `${s.composerDrafts[key]}\n${opts.displayText}`
                : opts.displayText || s.composerDrafts[key] || "",
          },
          slashDirectives: {
            ...s.slashDirectives,
            [key]: opts.slashDirective ?? s.slashDirectives[key] ?? null,
          },
          contextItems: {
            ...s.contextItems,
            [key]: [...(s.contextItems[key] ?? []), ...opts.contexts],
          },
          pastedAttachments: {
            ...s.pastedAttachments,
            [key]: [...(s.pastedAttachments[key] ?? []), ...opts.pastes],
          },
          diffQuotes: {
            ...s.diffQuotes,
            [key]: [...(s.diffQuotes[key] ?? []), ...opts.quotes],
          },
          ...(opts.nextLocalQueue
            ? { queuedPrompts: { ...s.queuedPrompts, [key]: opts.nextLocalQueue } }
            : {}),
        }));
        publishComposerDraftForScope(key, getState().composerDrafts[key] ?? "", true);
        ctx.actions.refreshSidebarView();
        if (composerScopeKey(getState()) === key) ctx.actions.focusComposer();
      };

      if (hostId && agentId && detail?.host.supports_server_queue && queueId) {
        const activeAgent = detail.agents.find((a) => a.agent_id === agentId);
        const serverTarget = activeAgent?.queued_prompts?.find((q) => q.queue_id === queueId);
        if (!serverTarget) return;
        const opKey = `${hostId}::${agentId}::${queueId}`;
        if (inflightQueueOps.has(opKey)) return;
        const extras = localQueuedDraftExtras.get(queueId);
        inflightQueueOps.add(opKey);
        try {
          await orbitIpc.removeQueuedPrompt(hostId, agentId, queueId);
        } catch (err) {
          notifyToast(formatSubmitErrorToast(err));
          return;
        } finally {
          inflightQueueOps.delete(opKey);
        }
        localQueuedDraftExtras.delete(queueId);
        const restoredContexts: ContextMentionItem[] =
          extras?.contexts ??
          (serverTarget.badges ?? [])
            .filter((b) => b.kind === "file" && b.path)
            .map((b, bIdx) => ({
              id: `ctx_q_${Date.now()}_${bIdx}`,
              kind: "file" as const,
              path: b.path as string,
              filename: b.label,
            }));
        appendToDraft({
          displayText: serverTarget.display_text,
          slashDirective: extras?.slashDirective,
          contexts: restoredContexts,
          pastes: extras?.pastes ?? [],
          quotes: extras?.quotes ?? [],
        });
        return;
      }

      const list = getState().queuedPrompts[key] ?? [];
      const target = list[index];
      if (!target) return;
      appendToDraft({
        displayText: target.displayText,
        slashDirective: target.slashDirective,
        contexts: target.contexts,
        pastes: target.pastes,
        quotes: target.quotes,
        nextLocalQueue: list.filter((_, idx) => idx !== index),
      });
    },


    async flushQueuedPromptImmediately(index: number, queueId?: string): Promise<void> {
      const hostId = getState().selectedHostId;
      const agentId = getState().selectedAgentId;
      if (!hostId || !agentId) return;
      const detail = getState().hostDetails[hostId];
      if (detail?.host.supports_server_queue && queueId) {
        const opKey = `${hostId}::${agentId}::${queueId}`;
        if (inflightQueueOps.has(opKey)) return;
        inflightQueueOps.add(opKey);
        try {
          await orbitIpc.flushQueuedPromptNow(hostId, agentId, queueId);
          localQueuedDraftExtras.delete(queueId);
          setState((s) => ({ ...s, sessionScrollNonce: s.sessionScrollNonce + 1 }));
        } catch (err) {
          notifyToast(formatSubmitErrorToast(err));
        } finally {
          inflightQueueOps.delete(opKey);
        }
        return;
      }

      const key = `${hostId}::${agentId}`;
      const list = getState().queuedPrompts[key] ?? [];
      const target = list[index];
      if (!target) return;

      setState((s) => ({
        ...s,
        sessionScrollNonce: s.sessionScrollNonce + 1,
        queuedPrompts: {
          ...s.queuedPrompts,
          [key]: list.filter((_, idx) => idx !== index),
        },
      }));
      const activeAgent = getState().hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId);
      const awaitingPermission = Boolean(activeAgent?.is_awaiting_permission);
      await orbitIpc.sendPrompt(hostId, agentId, target.wirePrompt, {
        displayPrompt: target.displayText,
        badges: target.badges,
        activeTurnBehavior: awaitingPermission ? "interrupt" : "steer",
        commandInvocation: target.commandInvocation ?? null,
      });
    },


    reorderQueuedPrompts(fromIndex: number, toIndex: number): void {
      if (fromIndex === toIndex || fromIndex < 0 || toIndex < 0) return;
      const hostId = getState().selectedHostId;
      const agentId = getState().selectedAgentId;
      const detail = hostId ? getState().hostDetails[hostId] : undefined;
      if (hostId && agentId && detail?.host.supports_server_queue) {
        const activeAgent = detail.agents.find((a) => a.agent_id === agentId);
        const current = activeAgent?.queued_prompts ?? [];
        if (fromIndex >= current.length || toIndex >= current.length) return;
        const previousQueued = current.slice();
        const nextQueued = current.slice();
        const [moved] = nextQueued.splice(fromIndex, 1);
        if (!moved) return;
        nextQueued.splice(toIndex, 0, moved);
        const nextIds = nextQueued.map((q) => q.queue_id);
        const tlKey = `${hostId}::${agentId}`;
        const applyQueueOrder = (targetQueue: typeof nextQueued, onlyIfMatchingIds?: string[]) => {
          setState((s) => {
            const curDetail = s.hostDetails[hostId];
            if (!curDetail) return s;
            const curAg = curDetail.agents.find((ag) => ag.agent_id === agentId);
            if (onlyIfMatchingIds) {
              const curIds = (curAg?.queued_prompts ?? []).map((q) => q.queue_id);
              if (
                curIds.length !== onlyIfMatchingIds.length ||
                curIds.some((id, idx) => id !== onlyIfMatchingIds[idx])
              ) {
                return s;
              }
            }
            const nextAgents = curDetail.agents.map((ag) =>
              ag.agent_id === agentId ? { ...ag, queued_prompts: targetQueue } : ag,
            );
            const curStage = s.stages[tlKey];
            const nextStages = curStage?.agent
              ? applyStageCacheUpdate(s, tlKey, {
                  ...curStage,
                  agent: { ...curStage.agent, queued_prompts: targetQueue },
                })
              : s.stages;
            return {
              ...s,
              hostDetails: {
                ...s.hostDetails,
                [hostId]: {
                  ...curDetail,
                  agents: nextAgents,
                },
              },
              stages: nextStages,
            };
          });
        };
        applyQueueOrder(nextQueued);
        void orbitIpc.reorderQueuedPrompts(hostId, agentId, nextIds).catch((err) => {
          applyQueueOrder(previousQueued, nextIds);
          notifyToast(formatSubmitErrorToast(err));
        });
        return;
      }

      const key = composerScopeKey(getState());
      const list = getState().queuedPrompts[key] ?? [];
      if (fromIndex >= list.length || toIndex >= list.length) return;
      const next = list.slice();
      const [moved] = next.splice(fromIndex, 1);
      if (!moved) return;
      next.splice(toIndex, 0, moved);
      setState((s) => ({
        ...s,
        queuedPrompts: {
          ...s.queuedPrompts,
          [key]: next,
        },
      }));
    },
  };
}
