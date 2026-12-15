import { t } from "@/lib/i18n";
import {
  formatProviderLabel,
  orbitIpc,
  type ProviderKind,
  type ReasoningEffort,
  type SideQuestionAttachment,
  type SideQuestionEntryView,
  type SideQuestionQuote,
  type SideQuestionStepRecord,
} from "@/lib/orbit-ipc";
import {
  applyOpenSidePanelTab,
  collectSideQuestionsForBaseScope,
  createSideQuestionThreadKey,
  formatSideQuestionTabTitle,
  parseSideQuestionStateScopeKey,
  sideQuestionStateScopeKey,
  sideQuestionTabId,
  sideQuestionTabStateKey,
} from "../side-panel-scope";
import { composerScopeKey, sideQuestionScopeKey } from "../store-helpers";
import type { OrbitStoreContext } from "../store-runtime";
import type {
  OrbitUiState,
  SidePanelOpenSource,
  SideQuestionEntry,
  SideQuestionModelOverride,
} from "../store-types";

export function createSideQuestionSlice(ctx: OrbitStoreContext) {
  const { draftPersistence, getState, notifyToast, setState } = ctx;
  const cancelledSideQuestionIds = new Set<string>();
  const sideQuestionRequestByEntryId = new Map<string, { hostId: string; requestId: string }>();
  const sideQuestionWarmThrottleAt = new Map<string, number>();
  const inFlightSideHydrations = new Set<string>();

  function resolveSideTarget(
    scopeOverride?: string,
    targetOverride?: {
      hostId?: string;
      agentId?: string | null;
      cwd?: string;
      isDraftNewSession?: boolean;
      threadKey?: string | null;
    },
  ) {
    const snap = getState();
    const hostId = targetOverride?.hostId ?? snap.selectedHostId;
    const isDraft =
      targetOverride?.isDraftNewSession !== undefined
        ? targetOverride.isDraftNewSession
        : targetOverride?.agentId !== undefined
          ? !targetOverride.agentId
          : snap.isDraftNewSession || !snap.selectedAgentId;
    const agentId =
      targetOverride?.agentId !== undefined
        ? targetOverride.agentId
        : isDraft
          ? null
          : snap.selectedAgentId;
    const detail = hostId ? snap.hostDetails[hostId] : undefined;
    const currentAgent =
      hostId && !isDraft && agentId
        ? detail?.agents.find((a) => a.agent_id === agentId) ??
          snap.stages[`${hostId}::${agentId}`]?.agent ??
          null
        : null;
    const cwd =
      currentAgent?.cwd ||
      targetOverride?.cwd ||
      snap.selectedWorkspaceCwd ||
      "~";
    const parsedOverride = scopeOverride ? parseSideQuestionStateScopeKey(scopeOverride) : null;
    const baseScope =
      parsedOverride?.baseScope ??
      (hostId
        ? isDraft || !agentId
          ? `draft::${hostId}`
          : `${hostId}::${agentId}`
        : sideQuestionScopeKey(snap));
    const threadKey =
      targetOverride?.threadKey !== undefined
        ? (targetOverride.threadKey?.trim() || null)
        : (parsedOverride?.threadKey ?? null);
    const scope = sideQuestionStateScopeKey(baseScope, threadKey);
    const hostCard = hostId
      ? snap.fleet.hosts.find((h) => h.host_id === hostId) ?? detail?.host ?? null
      : null;
    return { snap, hostId, isDraft, agentId, cwd, baseScope, threadKey, scope, detail, currentAgent, hostCard };
  }

  function resolveDefaultSideQuestionStateScope(snap: OrbitUiState): string {
    const activeTab = snap.sidePanelTabs.find((t) => t.id === snap.activeSidePanelTabId);
    if (activeTab?.kind === "side_question") {
      return sideQuestionTabStateKey(activeTab);
    }
    return sideQuestionScopeKey(snap);
  }

  function sideEntryViewToEntry(v: SideQuestionEntryView): SideQuestionEntry {
    return {
      id: v.entry_id,
      requestId: null,
      question: v.question,
      answer: v.answer,
      blocks: v.blocks ?? [],
      status: v.status,
      error: v.error ?? null,
      createdAtMs: v.created_at_ms,
      providerLabel: v.provider_label,
      thinking: v.thinking ?? "",
      steps: v.steps ?? [],
      writeBlocks: v.write_blocks ?? [],
      attachments: v.attachments ?? [],
      quotes: v.quotes ?? [],
      provider: v.provider,
      acpAgentId: v.acp_agent_id ?? null,
      model: v.model ?? null,
      strategy: v.strategy,
      syncedParentSeq: v.synced_parent_seq,
      usage: v.usage ?? null,
    };
  }

  function upsertSideStep(
    prev: readonly SideQuestionStepRecord[] | undefined,
    step: SideQuestionStepRecord,
  ): SideQuestionStepRecord[] {
    const list = prev ? [...prev] : [];
    const idx = list.findIndex((s) => s.step_id === step.step_id);
    if (idx >= 0) {
      list[idx] = { ...list[idx], ...step };
      return list;
    }
    list.push(step);
    return list;
  }

  return {
    openSideQuestionTab(opts?: {
      entryId?: string;
      threadKey?: string | null;
      newThread?: boolean;
      title?: string;
      skipWarm?: boolean;
      source?: SidePanelOpenSource;
      activate?: boolean;
    }): { tabId: string; threadKey: string | null; scopeKey: string } {
      const snap = getState();
      const resolvedBase = resolveSideTarget();
      const baseScope = resolvedBase.baseScope;
      let threadKey: string | null = null;
      let matchedEntryQuestion: string | null = null;

      if (opts?.newThread) {
        threadKey = opts.threadKey?.trim() || createSideQuestionThreadKey();
      } else {
        if (opts?.threadKey !== undefined) {
          threadKey = opts.threadKey?.trim() || null;
        }
        if (opts?.entryId) {
          const match = collectSideQuestionsForBaseScope(snap.sideQuestionsByScope, baseScope).find(
            (item) => item.entry.id === opts.entryId,
          );
          if (opts?.threadKey === undefined) {
            threadKey = match?.threadKey ?? null;
          }
          matchedEntryQuestion = match?.entry.question ?? null;
        } else if (opts?.threadKey === undefined) {
          const activeTab = snap.sidePanelTabs.find((t) => t.id === snap.activeSidePanelTabId);
          const existingSqTab =
            activeTab?.kind === "side_question"
              ? activeTab
              : [...snap.sidePanelTabs].reverse().find((t) => t.kind === "side_question") ?? null;
          threadKey = existingSqTab?.sideQuestionThreadKey ?? null;
        }
      }

      const tabId = sideQuestionTabId(threadKey);
      const stateScope = sideQuestionStateScopeKey(baseScope, threadKey);
      const title =
        opts?.title?.trim() ||
        (matchedEntryQuestion ? formatSideQuestionTabTitle(matchedEntryQuestion) : "Side Question");

      setState((s) => {
        const next = applyOpenSidePanelTab(
          s,
          {
            id: tabId,
            kind: "side_question",
            title,
            ...(threadKey ? { sideQuestionThreadKey: threadKey } : {}),
            sideQuestionEntryId: opts?.entryId,
          },
          {
            source: opts?.source ?? "user",
            activate: opts?.activate,
            updateExisting: (existing) => {
              const nextTitle =
                existing.title === "Side Question" && title !== "Side Question"
                  ? title
                  : existing.title;
              if (
                nextTitle === existing.title &&
                (opts?.entryId === undefined || existing.sideQuestionEntryId === opts.entryId)
              ) {
                return existing;
              }
              return {
                ...existing,
                title: nextTitle,
                ...(opts?.entryId !== undefined ? { sideQuestionEntryId: opts.entryId } : {}),
              };
            },
          },
        );
        const seededMeta =
          opts?.newThread && !next.sideQuestionMetaByScope[stateScope]
            ? {
                ...next.sideQuestionMetaByScope,
                [stateScope]: {
                  sideThreadId: null,
                  strategy: resolvedBase.agentId
                    ? ("context_snapshot" as const)
                    : ("workspace_only" as const),
                  syncedParentSeq: 0,
                  parentLatestSeq: 0,
                  warm: false,
                  cacheEligible: false,
                  provider: null,
                  acpAgentId: null,
                  model: null,
                  effort: null,
                  hydrated: true,
                },
              }
            : null;
        if (next.sidePanelOpen && next.activeSidePanelTabId === tabId) {
          return {
            ...next,
            ...(seededMeta ? { sideQuestionMetaByScope: seededMeta } : {}),
            sideQuestionFocusNonce: s.sideQuestionFocusNonce + 1,
          };
        }
        return seededMeta ? { ...next, sideQuestionMetaByScope: seededMeta } : next;
      });
      if (!opts?.newThread) {
        void ctx.actions.hydrateSideQuestionThread(stateScope, {
          hostId: resolvedBase.hostId ?? "",
          agentId: resolvedBase.agentId,
          cwd: resolvedBase.cwd,
          threadKey,
        });
      }
      if (resolvedBase.hostId && !opts?.skipWarm) {
        void ctx.actions.warmSideQuestionSession(stateScope, {
          hostId: resolvedBase.hostId,
          agentId: resolvedBase.agentId,
          cwd: resolvedBase.cwd,
          threadKey,
        });
      }
      return { tabId, threadKey, scopeKey: stateScope };
    },

    toggleSideQuestionTab(openOverride?: boolean): void {
      const snap = getState();
      const activeTab = snap.sidePanelTabs.find((t) => t.id === snap.activeSidePanelTabId);
      const isCurrentlyActive = snap.sidePanelOpen && activeTab?.kind === "side_question";
      if (openOverride === false || (openOverride === undefined && isCurrentlyActive)) {
        ctx.actions.toggleSidePanel(false);
        return;
      }
      ctx.actions.openSideQuestionTab({ source: "user" });
    },

    async hydrateSideQuestionThread(
      scopeOverride?: string,
      targetOverride?: {
        hostId: string;
        agentId: string | null;
        cwd: string;
        threadKey?: string | null;
      },
    ): Promise<void> {
      const resolved = resolveSideTarget(scopeOverride, targetOverride);
      if (!resolved.hostId || !resolved.hostCard?.supports_rich_side_sessions) return;
      const conn = resolved.hostCard.connection_state;
      if (conn !== "online_direct" && conn !== "online_relay") return;

      const dedupeKey = `${resolved.scope}::${resolved.cwd}`;
      if (inFlightSideHydrations.has(dedupeKey)) return;
      inFlightSideHydrations.add(dedupeKey);
      try {
        const thread = await orbitIpc.getSideQuestionThread(
          resolved.hostId,
          resolved.agentId,
          resolved.cwd,
          resolved.threadKey,
        );
        // Legacy daemon safety: an older daemon ignores `thread_key` and returns the shared
        // single-thread scope (`agent:<aid>` without `::<threadKey>`). Never overwrite an
        // isolated tab with entries from an un-keyed legacy thread.
        const matchesRequestedThread =
          !thread ||
          !resolved.threadKey ||
          thread.scope_key.endsWith(`::${resolved.threadKey}`);
        const effectiveThread = matchesRequestedThread ? thread : null;
        setState((s) => {
          const existingEntries = s.sideQuestionsByScope[resolved.scope] ?? [];
          const localOnlyEntries = existingEntries.filter(
            (e) => e.status === "streaming" || e.status === "error",
          );
          let mergedEntries = existingEntries;
          if (effectiveThread) {
            const serverEntries = effectiveThread.entries.map(sideEntryViewToEntry);
            const serverIds = new Set(serverEntries.map((e) => e.id));
            mergedEntries = [
              ...serverEntries,
              ...localOnlyEntries.filter((e) => !serverIds.has(e.id)),
            ];
          }
          const prevMeta = s.sideQuestionMetaByScope[resolved.scope];
          return {
            ...s,
            ...(effectiveThread
              ? {
                  sideQuestionsByScope: {
                    ...s.sideQuestionsByScope,
                    [resolved.scope]: mergedEntries,
                  },
                }
              : {}),
            sideQuestionMetaByScope: {
              ...s.sideQuestionMetaByScope,
              [resolved.scope]: effectiveThread
                ? {
                    sideThreadId: effectiveThread.side_thread_id,
                    strategy: effectiveThread.strategy,
                    syncedParentSeq: effectiveThread.synced_parent_seq,
                    parentLatestSeq: effectiveThread.parent_latest_seq,
                    warm: effectiveThread.warm,
                    cacheEligible: effectiveThread.strategy === "native_fork",
                    provider: effectiveThread.provider,
                    acpAgentId: effectiveThread.acp_agent_id ?? null,
                    model: effectiveThread.model ?? null,
                    effort: effectiveThread.effort ?? null,
                    hydrated: true,
                  }
                : {
                    sideThreadId: prevMeta?.sideThreadId ?? null,
                    strategy: prevMeta?.strategy ?? (resolved.agentId ? "context_snapshot" : "workspace_only"),
                    syncedParentSeq: prevMeta?.syncedParentSeq ?? 0,
                    parentLatestSeq: prevMeta?.parentLatestSeq ?? resolved.currentAgent?.latest_seq ?? 0,
                    warm: prevMeta?.warm ?? false,
                    cacheEligible: prevMeta?.cacheEligible ?? false,
                    provider: prevMeta?.provider ?? null,
                    acpAgentId: prevMeta?.acpAgentId ?? null,
                    model: prevMeta?.model ?? null,
                    effort: prevMeta?.effort ?? null,
                    hydrated: true,
                  },
            },
          };
        });
      } catch {
        // Best-effort hydration on open/switch.
      } finally {
        inFlightSideHydrations.delete(dedupeKey);
      }
    },

    async warmSideQuestionSession(
      scopeOverride?: string,
      targetOverride?: {
        hostId: string;
        agentId: string | null;
        cwd: string;
        threadKey?: string | null;
        provider?: ProviderKind;
        acpAgentId?: string | null;
        model?: string | null;
        effort?: ReasoningEffort | null;
        fastMode?: boolean | null;
      },
    ): Promise<void> {
      const resolved = resolveSideTarget(scopeOverride, targetOverride);
      if (!resolved.hostId || !resolved.hostCard?.supports_rich_side_sessions) return;
      const conn = resolved.hostCard.connection_state;
      if (conn !== "online_direct" && conn !== "online_relay") return;

      const override = resolved.snap.sideQuestionModelOverrideByScope[resolved.scope] ?? null;
      const provider =
        targetOverride?.provider ??
        override?.provider ??
        resolved.currentAgent?.provider ??
        resolved.snap.draftProvider;
      const acpAgentId =
        targetOverride?.acpAgentId !== undefined
          ? targetOverride.acpAgentId
          : override
            ? (override.acpAgentId ?? null)
            : (resolved.currentAgent?.acp_agent_id ?? resolved.snap.draftAcpAgentId ?? null);
      const model =
        targetOverride?.model !== undefined
          ? targetOverride.model
          : override
            ? override.model
            : (resolved.currentAgent?.model ?? resolved.snap.draftModels[provider] ?? null);
      const effort =
        targetOverride?.effort !== undefined
          ? targetOverride.effort
          : override
            ? (override.effort ?? null)
            : (resolved.currentAgent?.effort ?? resolved.snap.draftEffort ?? null);
      const fastMode =
        targetOverride?.fastMode !== undefined
          ? targetOverride.fastMode
          : override
            ? (override.fastMode ?? null)
            : (resolved.currentAgent?.fast_mode ?? resolved.snap.draftFastMode ?? null);

      const throttleKey = `${resolved.scope}::${provider}::${acpAgentId ?? ""}::${model ?? ""}`;
      const now = Date.now();
      const prevWarmAt = sideQuestionWarmThrottleAt.get(throttleKey) ?? 0;
      if (now - prevWarmAt < 4000) return;
      sideQuestionWarmThrottleAt.set(throttleKey, now);

      try {
        const res = await orbitIpc.warmSideSession({
          hostId: resolved.hostId,
          agentId: resolved.agentId,
          cwd: resolved.cwd,
          threadKey: resolved.threadKey,
          provider,
          acpAgentId,
          model,
          effort,
          fastMode,
        });
        setState((s) => {
          const prev = s.sideQuestionMetaByScope[resolved.scope];
          return {
            ...s,
            sideQuestionMetaByScope: {
              ...s.sideQuestionMetaByScope,
              [resolved.scope]: {
                sideThreadId: prev?.sideThreadId ?? null,
                strategy: res.strategy,
                syncedParentSeq: res.synced_parent_seq || prev?.syncedParentSeq || 0,
                parentLatestSeq: prev?.parentLatestSeq ?? resolved.currentAgent?.latest_seq ?? 0,
                warm: res.warm,
                cacheEligible: res.strategy === "native_fork",
                provider,
                acpAgentId,
                model,
                effort,
                hydrated: prev?.hydrated ?? false,
              },
            },
          };
        });
      } catch {
        // Best-effort 0-token pre-warm.
      }
    },

    setSideQuestionDraft(text: string, scopeOverride?: string): void {
      const scope = scopeOverride ?? sideQuestionScopeKey(getState());
      setState((s) => ({
        ...s,
        sideQuestionDrafts: { ...s.sideQuestionDrafts, [scope]: text },
      }));
    },

    setSideQuestionModelOverride(
      override: SideQuestionModelOverride | null,
      scopeOverride?: string,
    ): void {
      const scope = scopeOverride ?? sideQuestionScopeKey(getState());
      setState((s) => ({
        ...s,
        sideQuestionModelOverrideByScope: {
          ...s.sideQuestionModelOverrideByScope,
          [scope]: override,
        },
      }));
      void ctx.actions.warmSideQuestionSession(scope);
    },

    addSideQuestionQuote(quote: SideQuestionQuote, scopeOverride?: string): void {
      const scope = scopeOverride ?? sideQuestionScopeKey(getState());
      setState((s) => ({
        ...s,
        sideQuestionQuotesByScope: {
          ...s.sideQuestionQuotesByScope,
          [scope]: [...(s.sideQuestionQuotesByScope[scope] ?? []), quote],
        },
      }));
    },

    removeSideQuestionQuote(index: number, scopeOverride?: string): void {
      const scope = scopeOverride ?? sideQuestionScopeKey(getState());
      setState((s) => {
        const cur = s.sideQuestionQuotesByScope[scope];
        if (!cur || index < 0 || index >= cur.length) return s;
        const nextList = cur.filter((_, idx) => idx !== index);
        return {
          ...s,
          sideQuestionQuotesByScope: {
            ...s.sideQuestionQuotesByScope,
            [scope]: nextList,
          },
        };
      });
    },

    addSideQuestionAttachment(attachment: SideQuestionAttachment, scopeOverride?: string): void {
      const scope = scopeOverride ?? sideQuestionScopeKey(getState());
      setState((s) => {
        const cur = s.sideQuestionAttachmentsByScope[scope] ?? [];
        if (cur.some((a) => a.path === attachment.path)) return s;
        return {
          ...s,
          sideQuestionAttachmentsByScope: {
            ...s.sideQuestionAttachmentsByScope,
            [scope]: [...cur, attachment],
          },
        };
      });
    },

    removeSideQuestionAttachment(index: number, scopeOverride?: string): void {
      const scope = scopeOverride ?? sideQuestionScopeKey(getState());
      setState((s) => {
        const cur = s.sideQuestionAttachmentsByScope[scope];
        if (!cur || index < 0 || index >= cur.length) return s;
        return {
          ...s,
          sideQuestionAttachmentsByScope: {
            ...s.sideQuestionAttachmentsByScope,
            [scope]: cur.filter((_, idx) => idx !== index),
          },
        };
      });
    },

    askSideQuestionWithQuote(quote: SideQuestionQuote, prompt?: string): void {
      const opened = ctx.actions.openSideQuestionTab({ source: "user" });
      ctx.actions.addSideQuestionQuote(quote, opened.scopeKey);
      if (prompt?.trim()) {
        const snap = getState();
        const isDraft = snap.isDraftNewSession || !snap.selectedAgentId;
        void ctx.actions.submitSideQuestion(prompt.trim(), {
          hostId: snap.selectedHostId ?? "",
          scopeKey: opened.scopeKey,
          threadKey: opened.threadKey,
          isDraftNewSession: isDraft,
          agentId: isDraft ? null : snap.selectedAgentId,
          workspaceCwd: snap.selectedWorkspaceCwd,
        });
      }
    },

    async resetSideQuestionThread(
      clearHistory: boolean,
      scopeOverride?: string,
      targetOverride?: {
        hostId: string;
        agentId: string | null;
        cwd: string;
        threadKey?: string | null;
      },
    ): Promise<void> {
      const resolved = resolveSideTarget(scopeOverride, targetOverride);
      const scope = resolved.scope;
      const cancelStreamingInScope = (scope: string): string[] => {
        const cancelledIds: string[] = [];
        for (const e of getState().sideQuestionsByScope[scope] ?? []) {
          if (e.status !== "streaming") continue;
          cancelledIds.push(e.id);
          cancelledSideQuestionIds.add(e.id);
          const activeReq = sideQuestionRequestByEntryId.get(e.id);
          if (activeReq) {
            void orbitIpc.cancelSideQuestion(activeReq.hostId, activeReq.requestId).catch(() => {});
            sideQuestionRequestByEntryId.delete(e.id);
          }
        }
        return cancelledIds;
      };
      cancelStreamingInScope(scope);
      if (resolved.hostId && resolved.hostCard?.supports_rich_side_sessions) {
        await orbitIpc
          .resetSideQuestionThread(
            resolved.hostId,
            resolved.agentId,
            resolved.cwd,
            clearHistory,
            resolved.threadKey,
          )
          .catch(() => {});
      }
      const resetTabId = sideQuestionTabId(resolved.threadKey);
      setState((s) => {
        const nextEntries = { ...s.sideQuestionsByScope };
        if (clearHistory) {
          delete nextEntries[scope];
        }
        const prevMeta = s.sideQuestionMetaByScope[scope];
        const nextMeta = { ...s.sideQuestionMetaByScope };
        if (clearHistory) {
          delete nextMeta[scope];
        } else if (prevMeta) {
          nextMeta[scope] = {
            ...prevMeta,
            warm: false,
            syncedParentSeq: resolved.currentAgent?.latest_seq ?? prevMeta.parentLatestSeq,
            parentLatestSeq: resolved.currentAgent?.latest_seq ?? prevMeta.parentLatestSeq,
          };
        }
        let nextTabs = s.sidePanelTabs;
        if (clearHistory) {
          let changedTab = false;
          nextTabs = s.sidePanelTabs.map((tab) => {
            if (tab.id !== resetTabId || tab.kind !== "side_question") return tab;
            if (tab.title === "Side Question" && tab.sideQuestionEntryId === undefined) return tab;
            changedTab = true;
            return {
              ...tab,
              title: "Side Question",
              sideQuestionEntryId: undefined,
            };
          });
          if (!changedTab) {
            nextTabs = s.sidePanelTabs;
          }
        }
        return {
          ...s,
          ...(nextTabs !== s.sidePanelTabs ? { sidePanelTabs: nextTabs } : {}),
          sideQuestionsByScope: nextEntries,
          sideQuestionMetaByScope: nextMeta,
        };
      });
      if (!clearHistory) {
        // Immediately pre-warm fresh fork snapshot so next turn is instant.
        for (const k of Array.from(sideQuestionWarmThrottleAt.keys())) {
          if (k.startsWith(`${scope}::`)) sideQuestionWarmThrottleAt.delete(k);
        }
        void ctx.actions.warmSideQuestionSession(scope, targetOverride);
        notifyToast(t("sideQuestion.refreshedToast"));
      }
    },

    clearSideQuestions(scopeOverride?: string): void {
      void ctx.actions.resetSideQuestionThread(true, scopeOverride);
    },

    cancelSideQuestion(scopeOverride?: string): void {
      const scope = scopeOverride ?? resolveDefaultSideQuestionStateScope(getState());
      const list = getState().sideQuestionsByScope[scope];
      if (!list) return;
      const streamingEntries = list.filter((e) => e.status === "streaming");
      if (streamingEntries.length === 0) return;
      const streamingIds = streamingEntries.map((e) => e.id);
      for (const entry of streamingEntries) {
        cancelledSideQuestionIds.add(entry.id);
        const activeReq = sideQuestionRequestByEntryId.get(entry.id);
        if (activeReq) {
          void orbitIpc
            .cancelSideQuestion(activeReq.hostId, activeReq.requestId)
            .catch(() => {});
          sideQuestionRequestByEntryId.delete(entry.id);
        }
      }
      setState((s) => {
        const cur = s.sideQuestionsByScope[scope];
        if (!cur) return s;
        return {
          ...s,
          sideQuestionsByScope: {
            ...s.sideQuestionsByScope,
            [scope]: cur.map((e) =>
              streamingIds.includes(e.id)
                ? {
                    ...e,
                    status: "cancelled" as const,
                    error: null,
                  }
                : e,
            ),
          },
        };
      });
    },

    sendSideQuestionToMainChat(
      text: string,
      opts?: { sendImmediately?: boolean; scopeOverride?: string },
    ): void {
      const trimmed = text.trim();
      if (!trimmed) return;
      const activeComposerKey = composerScopeKey(getState());
      const normalizedOverride = opts?.scopeOverride
        ? parseSideQuestionStateScopeKey(opts.scopeOverride).baseScope
        : undefined;
      const key = normalizedOverride ?? activeComposerKey;
      const existing = (getState().composerDrafts[key] ?? "").trim();
      const nextDraft = existing ? `${existing}\n\n${trimmed}` : trimmed;
      setState((s) => ({
        ...s,
        composerDrafts: { ...s.composerDrafts, [key]: nextDraft },
      }));
      ctx.actions.syncComposerDraftScope(key, nextDraft, true);
      if (opts?.sendImmediately && key === activeComposerKey) {
        void ctx.actions.submitComposer(false);
        notifyToast(t("sideQuestion.sentToMainToast"));
      } else {
        if (key === activeComposerKey) {
          ctx.actions.focusComposer();
        }
        notifyToast(t("sideQuestion.copiedToComposerToast"));
      }
    },

    promoteSideQuestionToComposer(text: string, scopeOverride?: string): void {
      ctx.actions.sendSideQuestionToMainChat(text, { scopeOverride });
    },

    async promoteSideQuestionToSession(opts?: {
      scopeOverride?: string;
      hostId?: string;
      agentId?: string | null;
      cwd?: string;
      threadKey?: string | null;
      worktree?: boolean;
      branch?: string | null;
      baseRef?: string | null;
      title?: string | null;
      initialPrompt?: string | null;
    }): Promise<string | null> {
      const resolved = resolveSideTarget(opts?.scopeOverride, {
        hostId: opts?.hostId,
        agentId: opts?.agentId,
        cwd: opts?.cwd,
        threadKey: opts?.threadKey,
      });
      if (!resolved.hostId) {
        notifyToast(t("sideQuestion.connectHostFirst"));
        return null;
      }
      try {
        const result = await orbitIpc.promoteSideQuestionToSession({
          hostId: resolved.hostId,
          agentId: resolved.agentId,
          cwd: resolved.cwd,
          threadKey: resolved.threadKey,
          worktree: Boolean(opts?.worktree),
          branch: opts?.branch ?? null,
          baseRef: opts?.baseRef ?? null,
          title: opts?.title ?? null,
          initialPrompt: opts?.initialPrompt ?? null,
        });
        await ctx.actions.reloadHostDetail(resolved.hostId, true);
        const promotedAgentId = result.agent.agent_id;
        ctx.actions.selectAgent(resolved.hostId, promotedAgentId);
        notifyToast(
          opts?.worktree
            ? t("sideQuestion.promotedWorktreeToast")
            : t("sideQuestion.promotedToast"),
        );
        return promotedAgentId;
      } catch (err) {
        notifyToast(String(err));
        return null;
      }
    },

    async submitSideQuestion(
      rawQuestion?: string,
      targetOverride?: {
        hostId: string;
        scopeKey?: string;
        threadKey?: string | null;
        isDraftNewSession: boolean;
        agentId: string | null;
        workspaceCwd: string;
        draftProvider?: ProviderKind;
        draftAcpAgentId?: string | null;
        draftModels?: Partial<Record<ProviderKind, string | null>>;
        forceFreshFork?: boolean;
      },
    ): Promise<void> {
      const hostId = targetOverride?.hostId ?? getState().selectedHostId;
      if (!hostId) {
        notifyToast(t("sideQuestion.connectHostFirst"));
        return;
      }

      const isDraft = targetOverride ? targetOverride.isDraftNewSession : getState().isDraftNewSession;
      const targetAgentId = targetOverride ? targetOverride.agentId : getState().selectedAgentId;
      const baseScope =
        targetOverride?.scopeKey
          ? parseSideQuestionStateScopeKey(targetOverride.scopeKey).baseScope
          : isDraft || !targetAgentId
            ? `draft::${hostId}`
            : `${hostId}::${targetAgentId}`;
      const threadKey =
        targetOverride?.threadKey !== undefined
          ? (targetOverride.threadKey?.trim() || null)
          : targetOverride?.scopeKey
            ? parseSideQuestionStateScopeKey(targetOverride.scopeKey).threadKey
            : null;
      const scope = targetOverride?.scopeKey ?? sideQuestionStateScopeKey(baseScope, threadKey);
      const pendingQuotes = getState().sideQuestionQuotesByScope[scope] ?? [];
      const pendingAttachments = getState().sideQuestionAttachmentsByScope[scope] ?? [];
      const rawDraftText = (rawQuestion ?? getState().sideQuestionDrafts[scope] ?? "").trim();
      const question =
        rawDraftText ||
        (pendingQuotes.length > 0
          ? t("sideQuestion.explainAttachedContext")
          : pendingAttachments.length > 0
            ? t("sideQuestion.inspectAttachedFiles")
            : "");
      if (!question) return;

      const isFirstTurnInThread = (getState().sideQuestionsByScope[scope]?.length ?? 0) === 0;
      const forceFreshFork =
        targetOverride?.forceFreshFork ?? Boolean(threadKey && isFirstTurnInThread);

      const detail = getState().hostDetails[hostId];
      const hostCard =
        getState().fleet.hosts.find((h) => h.host_id === hostId) ?? detail?.host ?? null;
      const supportsRichSide = Boolean(hostCard?.supports_rich_side_sessions);
      const currentAgent =
        !isDraft && targetAgentId
          ? detail?.agents.find((a) => a.agent_id === targetAgentId) ??
            getState().stages[`${hostId}::${targetAgentId}`]?.agent ??
            null
          : null;

      const modelOverride = getState().sideQuestionModelOverrideByScope[scope] ?? null;
      const provider =
        modelOverride?.provider ??
        currentAgent?.provider ??
        targetOverride?.draftProvider ??
        getState().draftProvider;
      const draftModels = targetOverride?.draftModels ?? getState().draftModels;
      const draftAcpAgentId =
        targetOverride?.draftAcpAgentId !== undefined
          ? targetOverride.draftAcpAgentId
          : getState().draftAcpAgentId;
      const acpAgentId = modelOverride
        ? (modelOverride.acpAgentId ?? null)
        : (currentAgent?.acp_agent_id ?? draftAcpAgentId ?? null);
      const model = modelOverride
        ? modelOverride.model
        : (currentAgent?.model ?? draftModels[provider] ?? null);
      const effort = modelOverride
        ? (modelOverride.effort ?? null)
        : (currentAgent?.effort ?? getState().draftEffort ?? null);
      const fastMode = modelOverride
        ? (modelOverride.fastMode ?? null)
        : (currentAgent?.fast_mode ?? getState().draftFastMode ?? null);
      const cwd =
        currentAgent?.cwd || targetOverride?.workspaceCwd || getState().selectedWorkspaceCwd || "~";
      const providerLabel =
        !modelOverride && currentAgent?.provider_label
          ? currentAgent.provider_label
          : provider === "acp"
            ? (acpAgentId ?? formatProviderLabel("acp"))
            : formatProviderLabel(provider);

      // Upgraded daemons build authoritative full SQLite context & native forks on the host;
      // only compute client-side summary for legacy daemons without `supports_rich_side_sessions`.
      let contextSummary = "";
      if (!supportsRichSide) {
        const gitReview = getState().gitReviews[`${hostId}::${cwd}`] ?? null;
        const branchName =
          gitReview?.status?.branch ??
          detail?.workspaces.find((w) => w.cwd === cwd)?.git_branch ??
          null;
        const rustContext =
          !isDraft && targetAgentId
            ? await orbitIpc
                .buildSideQuestionContext(hostId, targetAgentId, 3000)
                .catch(() => "")
            : "";
        const priorSideTurns = (getState().sideQuestionsByScope[scope] ?? [])
          .filter((e) => e.status === "done" && e.answer.trim().length > 0)
          .slice(-4);
        const priorHistoryBlock =
          priorSideTurns.length > 0
            ? `\n\nPrior side-thread Q&A:\n${priorSideTurns
                .map(
                  (e, i) =>
                    `Q${i + 1}: ${e.question.slice(0, 400)}\nA${i + 1}: ${e.answer.slice(0, 900)}`,
                )
                .join("\n\n")}`
            : "";
        const baseContext =
          rustContext || `Workspace: ${cwd || "~"}${branchName ? ` (branch: ${branchName})` : ""}`;
        contextSummary = `${baseContext}${priorHistoryBlock}`;
      }

      const entryId = `sq_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      const newEntry: SideQuestionEntry = {
        id: entryId,
        requestId: null,
        question,
        answer: "",
        blocks: [],
        status: "streaming",
        error: null,
        createdAtMs: Date.now(),
        providerLabel,
        thinking: "",
        steps: [],
        writeBlocks: [],
        attachments: pendingAttachments,
        quotes: pendingQuotes,
        provider,
        acpAgentId,
        model,
      };

      const targetTabId = sideQuestionTabId(threadKey);
      const tabTitle = formatSideQuestionTabTitle(question);
      const stillViewingTarget =
        getState().selectedHostId === hostId &&
        (getState().isDraftNewSession || !getState().selectedAgentId) === (isDraft || !targetAgentId) &&
        (isDraft || !targetAgentId || getState().selectedAgentId === targetAgentId);
      if (!targetOverride || stillViewingTarget) {
        const snapBefore = getState();
        const alreadyActive =
          snapBefore.sidePanelOpen && snapBefore.activeSidePanelTabId === targetTabId;
        if (!alreadyActive) {
          ctx.actions.openSideQuestionTab({
            source: "user",
            threadKey,
            title: tabTitle,
            skipWarm: true,
          });
        }
      }
      setState((s) => {
        const tabIdx = s.sidePanelTabs.findIndex((t) => t.id === targetTabId);
        let nextTabs = s.sidePanelTabs;
        if (tabIdx >= 0 && s.sidePanelTabs[tabIdx].title === "Side Question" && tabTitle !== "Side Question") {
          nextTabs = s.sidePanelTabs.slice();
          nextTabs[tabIdx] = { ...s.sidePanelTabs[tabIdx], title: tabTitle };
        }
        return {
          ...s,
          ...(nextTabs !== s.sidePanelTabs ? { sidePanelTabs: nextTabs } : {}),
          sideQuestionDrafts: { ...s.sideQuestionDrafts, [scope]: "" },
          sideQuestionQuotesByScope: { ...s.sideQuestionQuotesByScope, [scope]: [] },
          sideQuestionAttachmentsByScope: { ...s.sideQuestionAttachmentsByScope, [scope]: [] },
          sideQuestionsByScope: {
            ...s.sideQuestionsByScope,
            [scope]: [...(s.sideQuestionsByScope[scope] ?? []), newEntry],
          },
        };
      });
      draftPersistence.flushNow();

      let accumText = "";
      let accumThinking = "";
      let receivedNativeBlocks = false;
      let parseTimer: ReturnType<typeof setTimeout> | null = null;
      let parseRevision = 0;

      let activeScope = scope;
      const findEntryScopeKey = (
        map: Readonly<Record<string, readonly SideQuestionEntry[]>>,
      ): string | null => {
        if (map[activeScope]?.some((item) => item.id === entryId)) {
          return activeScope;
        }
        for (const [candidateScope, list] of Object.entries(map)) {
          if (list.some((item) => item.id === entryId)) {
            return candidateScope;
          }
        }
        return null;
      };

      const patchEntry = (mutator: (entry: SideQuestionEntry) => SideQuestionEntry) => {
        setState((s) => {
          const targetScope = findEntryScopeKey(s.sideQuestionsByScope);
          if (!targetScope) return s;
          activeScope = targetScope;
          const list = s.sideQuestionsByScope[targetScope];
          if (!list) return s;
          const idx = list.findIndex((item) => item.id === entryId);
          if (idx < 0) return s;
          const nextList = [...list];
          nextList[idx] = mutator(nextList[idx]);
          return {
            ...s,
            sideQuestionsByScope: {
              ...s.sideQuestionsByScope,
              [targetScope]: nextList,
            },
          };
        });
      };

      const scheduleLegacyMarkdownParse = (text: string, streaming: boolean) => {
        const rev = ++parseRevision;
        if (parseTimer) {
          clearTimeout(parseTimer);
          parseTimer = null;
        }
        const run = () => {
          void orbitIpc
            .parseMarkdownPreview(text, streaming)
            .then((blocks) => {
              if (rev !== parseRevision && streaming) return;
              if (blocks.length > 0) {
                patchEntry((e) => ({ ...e, blocks }));
              }
            })
            .catch(() => {});
        };
        if (streaming) {
          parseTimer = setTimeout(run, 85);
        } else {
          run();
        }
      };

      try {
        const reqId = await orbitIpc.askSideQuestion(
          {
            hostId,
            agentId: isDraft ? null : targetAgentId,
            cwd,
            threadKey,
            provider,
            acpAgentId,
            model,
            effort,
            fastMode,
            question,
            contextSummary,
            attachments: pendingAttachments,
            quotes: pendingQuotes,
            forceFreshFork,
            entryId,
          },
          (ev) => {
            if (cancelledSideQuestionIds.has(entryId)) {
              if (parseTimer) {
                clearTimeout(parseTimer);
                parseTimer = null;
              }
              return;
            }
            switch (ev.kind) {
              case "session_meta": {
                patchEntry((e) => ({
                  ...e,
                  strategy: ev.strategy,
                  syncedParentSeq: ev.synced_parent_seq,
                  provider: ev.effective_provider,
                  acpAgentId: ev.effective_acp_agent_id ?? e.acpAgentId,
                  model: ev.effective_model ?? e.model,
                }));
                setState((s) => {
                  const targetScope = findEntryScopeKey(s.sideQuestionsByScope);
                  if (!targetScope) return s;
                  activeScope = targetScope;
                  return {
                    ...s,
                    sideQuestionMetaByScope: {
                      ...s.sideQuestionMetaByScope,
                      [targetScope]: {
                        sideThreadId: ev.side_thread_id,
                        strategy: ev.strategy,
                        syncedParentSeq: ev.synced_parent_seq,
                        parentLatestSeq: ev.parent_latest_seq,
                        warm: true,
                        cacheEligible: ev.cache_eligible,
                        provider: ev.effective_provider,
                        acpAgentId: ev.effective_acp_agent_id ?? null,
                        model: ev.effective_model ?? null,
                        effort,
                        hydrated: true,
                      },
                    },
                  };
                });
                break;
              }
              case "thinking_delta": {
                accumThinking += ev.text_delta;
                patchEntry((e) => ({ ...e, thinking: accumThinking }));
                break;
              }
              case "step_started":
              case "step_updated": {
                patchEntry((e) => ({
                  ...e,
                  steps: upsertSideStep(e.steps, ev.step),
                }));
                break;
              }
              case "write_blocked": {
                patchEntry((e) => {
                  const prev = e.writeBlocks ?? [];
                  if (
                    prev.some(
                      (w) => w.tool_name === ev.notice.tool_name && w.reason === ev.notice.reason,
                    )
                  ) {
                    return e;
                  }
                  return { ...e, writeBlocks: [...prev, ev.notice] };
                });
                break;
              }
              case "blocks": {
                receivedNativeBlocks = true;
                if (parseTimer) {
                  clearTimeout(parseTimer);
                  parseTimer = null;
                }
                patchEntry((e) => ({ ...e, blocks: ev.blocks }));
                break;
              }
              case "delta": {
                accumText += ev.text_delta;
                patchEntry((e) => ({ ...e, answer: accumText, status: "streaming" }));
                if (!receivedNativeBlocks && !supportsRichSide) {
                  scheduleLegacyMarkdownParse(accumText, true);
                }
                break;
              }
              case "done": {
                sideQuestionRequestByEntryId.delete(entryId);
                const finalText = ev.full_text || accumText;
                const hasError = Boolean(ev.error && ev.error.trim().length > 0);
                const isCancelled = Boolean(ev.cancelled);
                const finalBlocks = ev.blocks && ev.blocks.length > 0 ? ev.blocks : undefined;
                patchEntry((e) => ({
                  ...e,
                  answer: finalText,
                  blocks: finalBlocks ?? e.blocks,
                  status: isCancelled ? "cancelled" : hasError ? "error" : "done",
                  error: isCancelled ? null : ev.error,
                  usage: ev.usage ?? e.usage ?? null,
                }));
                if (!finalBlocks && finalText.trim()) {
                  scheduleLegacyMarkdownParse(finalText, false);
                }
                break;
              }
            }
          },
        );
        if (reqId) {
          if (cancelledSideQuestionIds.has(entryId)) {
            void orbitIpc.cancelSideQuestion(hostId, reqId).catch(() => {});
          } else {
            sideQuestionRequestByEntryId.set(entryId, { hostId, requestId: reqId });
            patchEntry((e) => ({ ...e, requestId: reqId }));
          }
        }
      } catch (err) {
        if (parseTimer) {
          clearTimeout(parseTimer);
          parseTimer = null;
        }
        sideQuestionRequestByEntryId.delete(entryId);
        if (!cancelledSideQuestionIds.has(entryId)) {
          patchEntry((e) => ({
            ...e,
            status: "error",
            error: String(err),
          }));
        }
      } finally {
        cancelledSideQuestionIds.delete(entryId);
      }
    },
  };
}
