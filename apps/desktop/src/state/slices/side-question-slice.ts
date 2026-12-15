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
  SIDE_PANEL_MAX_SCOPES,
  applyOpenSidePanelTab,
  collectSideQuestionsForBaseScope,
  createSideQuestionThreadKey,
  formatSideQuestionTabTitle,
  parseSidePanelScopeKey,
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
  const cancelByEntryId = new Map<string, () => void>();
  const warmByScope = new Map<string, { key: string; at: number }>();
  const pendingReset = new Map<string, Promise<void>>();
  const pendingHistory = new Map<string, { cwd: string }>();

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
    const parsedOverride = scopeOverride ? parseSideQuestionStateScopeKey(scopeOverride) : null;
    const owner = parseSidePanelScopeKey(parsedOverride?.baseScope);
    const hostId = targetOverride?.hostId ?? owner?.hostId ?? snap.selectedHostId;
    const selectedAgent = !snap.isDraftNewSession && hostId === snap.selectedHostId
      ? snap.selectedAgentId
      : null;
    const scopedAgent = owner ? owner.agentId : selectedAgent;
    const agentId = targetOverride?.isDraftNewSession
      ? null
      : targetOverride?.agentId !== undefined ? targetOverride.agentId : scopedAgent;
    const isDraft = !agentId;
    const detail = hostId ? snap.hostDetails[hostId] : undefined;
    const currentAgent =
      hostId && agentId
        ? detail?.agents.find((a) => a.agent_id === agentId) ??
          snap.stages[`${hostId}::${agentId}`]?.agent ??
          null
        : null;
    const baseScope = parsedOverride?.baseScope ?? sideQuestionScopeKey({
      selectedHostId: hostId,
      selectedAgentId: agentId,
      isDraftNewSession: isDraft,
    });
    const threadKey =
      targetOverride?.threadKey !== undefined
        ? (targetOverride.threadKey?.trim() || null)
        : (parsedOverride?.threadKey ?? null);
    const scope = sideQuestionStateScopeKey(baseScope, threadKey);
    const cwd =
      currentAgent?.cwd ||
      targetOverride?.cwd ||
      snap.sidePanelTabs.find((tab) =>
        tab.kind === "side_question" && sideQuestionTabStateKey(tab) === scope
      )?.cwd ||
      (baseScope === sideQuestionScopeKey(snap) && snap.selectedWorkspaceCwd) ||
      "~";
    const hostCard = hostId
      ? snap.fleet.hosts.find((h) => h.host_id === hostId) ?? detail?.host ?? null
      : null;
    return { snap, hostId, isDraft, agentId, cwd, baseScope, threadKey, scope, detail, currentAgent, hostCard };
  }

  // Legacy hosts need a client-side snapshot of the turns preceding this question.
  async function legacyContext(target: ReturnType<typeof resolveSideTarget>): Promise<string> {
    const { snap, scope, hostId, agentId: targetAgentId, cwd, detail } = target;
    const gitReview = snap.gitReviews[`${hostId}::${cwd}`] ?? null;
    const branchName =
      gitReview?.status?.branch ??
      detail?.workspaces.find((w) => w.cwd === cwd)?.git_branch ??
      null;
    const rustContext =
      hostId && targetAgentId
        ? await orbitIpc
            .buildSideQuestionContext(hostId, targetAgentId, 3000)
            .catch(() => "")
        : "";
    const priorSideTurns = (snap.sideQuestionsByScope[scope] ?? [])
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
    return baseContext + priorHistoryBlock;
  }

  function resolveDefaultSideQuestionStateScope(snap: OrbitUiState): string {
    const activeTab = snap.sidePanelTabs.find((t) => t.id === snap.activeSidePanelTabId);
    if (activeTab?.kind === "side_question") {
      return sideQuestionTabStateKey(activeTab);
    }
    return sideQuestionScopeKey(snap);
  }

  function cancelStreamingInScope(scope: string) {
    const entries = getState().sideQuestionsByScope[scope];
    if (!entries?.some((entry) => entry.status === "streaming")) return;
    for (const entry of entries) {
      if (entry.status === "streaming") cancelByEntryId.get(entry.id)?.();
    }
    setState((s) => ({
      ...s,
      sideQuestionsByScope: {
        ...s.sideQuestionsByScope,
        [scope]: entries.map((entry) =>
          entry.status === "streaming" ? { ...entry, status: "cancelled", error: null } : entry,
        ),
      },
    }));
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

      const { scope, cwd } = resolved;
      if (pendingHistory.get(scope)?.cwd === cwd) return;
      const read = { cwd };
      pendingHistory.set(scope, read);
      const initialEntries = resolved.snap.sideQuestionsByScope[scope];
      const initialMeta = resolved.snap.sideQuestionMetaByScope[scope];
      try {
        const reset = pendingReset.get(scope);
        if (reset) await reset;
        if (pendingHistory.get(scope) !== read) return;
        const thread = await orbitIpc.getSideQuestionThread(
          resolved.hostId,
          resolved.agentId,
          resolved.cwd,
          resolved.threadKey,
        );
        if (pendingHistory.get(scope) !== read) return;
        // Legacy daemon safety: an older daemon ignores `thread_key` and returns the shared
        // single-thread scope (`agent:<aid>` without `::<threadKey>`). Never overwrite an
        // isolated tab with entries from an un-keyed legacy thread.
        const matchesRequestedThread =
          !thread ||
          !resolved.threadKey ||
          thread.scope_key.endsWith(`::${resolved.threadKey}`);
        const effectiveThread = matchesRequestedThread ? thread : null;
        setState((s) => {
          let entries = s.sideQuestionsByScope[scope] ?? [];
          if (effectiveThread) {
            const byId = new Map<string, SideQuestionEntry>();
            for (const entry of effectiveThread.entries) {
              byId.set(entry.entry_id, sideEntryViewToEntry(entry));
            }
            // Preserve any turn updated while the history read was in flight.
            const original = entries === initialEntries ? null : new Set(initialEntries);
            for (const entry of entries) {
              const changed = original && !original.has(entry);
              const local = entry.status === "streaming" || entry.status === "error";
              if (changed || cancelByEntryId.has(entry.id) || (local && !byId.has(entry.id))) {
                byId.set(entry.id, entry);
              }
            }
            entries = [...byId.values()];
          }
          const prevMeta = s.sideQuestionMetaByScope[scope];
          const keepMeta = prevMeta?.hydrated && prevMeta !== initialMeta;
          return {
            ...s,
            ...(effectiveThread
              ? {
                  sideQuestionsByScope: {
                    ...s.sideQuestionsByScope,
                    [scope]: entries,
                  },
                }
              : {}),
            sideQuestionMetaByScope: {
              ...s.sideQuestionMetaByScope,
              [scope]: effectiveThread && !keepMeta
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
        if (pendingHistory.get(scope) === read) pendingHistory.delete(scope);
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

      const { scope, cwd } = resolved;
      const key = JSON.stringify([cwd, provider, acpAgentId, model, effort, fastMode]);
      const at = Date.now();
      const last = warmByScope.get(scope);
      if (last?.key === key && at - last.at < 4000) return;
      const request = { key, at };
      warmByScope.delete(scope);
      warmByScope.set(scope, request);
      if (warmByScope.size > SIDE_PANEL_MAX_SCOPES) {
        const oldest = warmByScope.keys().next();
        if (!oldest.done) warmByScope.delete(oldest.value);
      }

      try {
        const reset = pendingReset.get(scope);
        if (reset) await reset;
        if (warmByScope.get(scope) !== request) return;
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
        if (warmByScope.get(scope) !== request) return;
        setState((s) => {
          const prev = s.sideQuestionMetaByScope[scope];
          return {
            ...s,
            sideQuestionMetaByScope: {
              ...s.sideQuestionMetaByScope,
              [scope]: {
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
      pendingHistory.delete(scope);
      warmByScope.delete(scope);
      cancelStreamingInScope(scope);
      const { hostId, agentId, cwd, threadKey } = resolved;
      const previous = pendingReset.get(scope);
      const reset = async () => {
        if (previous) await previous;
        if (hostId && resolved.hostCard?.supports_rich_side_sessions) {
          await orbitIpc.resetSideQuestionThread(hostId, agentId, cwd, clearHistory, threadKey)
            .catch(() => {});
        }
      };
      const pending = reset();
      pendingReset.set(scope, pending);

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
            if (tab.id !== resetTabId || tab.kind !== "side_question" ||
                sideQuestionTabStateKey(tab) !== scope) return tab;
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
      await pending;
      if (pendingReset.get(scope) !== pending) return;
      pendingReset.delete(scope);
      if (!clearHistory && !getState().sideQuestionsByScope[scope]?.some((e) => e.status === "streaming")) {
        void ctx.actions.warmSideQuestionSession(scope, targetOverride);
        notifyToast(t("sideQuestion.refreshedToast"));
      }
    },

    clearSideQuestions(scopeOverride?: string): void {
      void ctx.actions.resetSideQuestionThread(true, scopeOverride);
    },

    cancelSideQuestion(scopeOverride?: string): void {
      const scope = scopeOverride ?? resolveDefaultSideQuestionStateScope(getState());
      cancelStreamingInScope(scope);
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
        if (composerScopeKey(getState()) === composerScopeKey(resolved.snap)) {
          ctx.actions.selectAgent(resolved.hostId, promotedAgentId);
        }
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
      const resolved = resolveSideTarget(targetOverride?.scopeKey, targetOverride && {
        hostId: targetOverride.hostId,
        agentId: targetOverride.agentId,
        isDraftNewSession: targetOverride.isDraftNewSession,
        cwd: targetOverride.workspaceCwd,
        threadKey: targetOverride.threadKey,
      });
      const {
        snap, hostId, agentId: targetAgentId, isDraft, scope, threadKey, cwd, currentAgent,
      } = resolved;
      if (!hostId) {
        notifyToast(t("sideQuestion.connectHostFirst"));
        return;
      }

      const pendingQuotes = snap.sideQuestionQuotesByScope[scope] ?? [];
      const pendingAttachments = snap.sideQuestionAttachmentsByScope[scope] ?? [];
      const rawDraftText = (rawQuestion ?? snap.sideQuestionDrafts[scope] ?? "").trim();
      const question =
        rawDraftText ||
        (pendingQuotes.length > 0
          ? t("sideQuestion.explainAttachedContext")
          : pendingAttachments.length > 0
            ? t("sideQuestion.inspectAttachedFiles")
            : "");
      if (!question) return;

      const isFirstTurnInThread = (snap.sideQuestionsByScope[scope]?.length ?? 0) === 0;
      const forceFreshFork =
        targetOverride?.forceFreshFork ?? Boolean(threadKey && isFirstTurnInThread);

      const supportsRichSide = Boolean(resolved.hostCard?.supports_rich_side_sessions);
      const modelOverride = snap.sideQuestionModelOverrideByScope[scope] ?? null;
      const provider =
        modelOverride?.provider ??
        currentAgent?.provider ??
        targetOverride?.draftProvider ??
        snap.draftProvider;
      const draftModels = targetOverride?.draftModels ?? snap.draftModels;
      const draftAcpAgentId =
        targetOverride?.draftAcpAgentId !== undefined
          ? targetOverride.draftAcpAgentId
          : snap.draftAcpAgentId;
      const acpAgentId = modelOverride
        ? (modelOverride.acpAgentId ?? null)
        : (currentAgent?.acp_agent_id ?? draftAcpAgentId ?? null);
      const model = modelOverride
        ? modelOverride.model
        : (currentAgent?.model ?? draftModels[provider] ?? null);
      const effort = modelOverride
        ? (modelOverride.effort ?? null)
        : (currentAgent?.effort ?? snap.draftEffort ?? null);
      const fastMode = modelOverride
        ? (modelOverride.fastMode ?? null)
        : (currentAgent?.fast_mode ?? snap.draftFastMode ?? null);
      const providerLabel =
        !modelOverride && currentAgent?.provider_label
          ? currentAgent.provider_label
          : provider === "acp"
            ? (acpAgentId ?? formatProviderLabel("acp"))
            : formatProviderLabel(provider);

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
        const tabIdx = s.sidePanelTabs.findIndex((tab) =>
          tab.id === targetTabId && tab.kind === "side_question" && sideQuestionTabStateKey(tab) === scope
        );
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

      const invalidatePreview = () => {
        parseRevision++;
        if (parseTimer) {
          clearTimeout(parseTimer);
          parseTimer = null;
        }
      };

      const scheduleLegacyMarkdownParse = (text: string, streaming: boolean) => {
        invalidatePreview();
        const rev = parseRevision;
        const run = () => {
          void orbitIpc
            .parseMarkdownPreview(text, streaming)
            .then((blocks) => {
              if (rev !== parseRevision) return;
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

      // The IPC acknowledgement and the stream can finish in either order.
      let requestId: string | null = null;
      let cancelled = false;
      const finish = () => {
        cancelByEntryId.delete(entryId);
        invalidatePreview();
      };
      const interrupt = (id: string) => {
        void orbitIpc.cancelSideQuestion(hostId, id).catch(() => {});
      };
      cancelByEntryId.set(entryId, () => {
        cancelled = true;
        finish();
        if (requestId) interrupt(requestId);
      });

      try {
        // A clear deletes the remote thread. Start the new turn only after deletion finishes.
        const reset = pendingReset.get(scope);
        if (reset) await reset;
        if (cancelled) return;
        const contextSummary = supportsRichSide ? "" : await legacyContext(resolved);
        if (cancelled) return;
        const reqId = await orbitIpc.askSideQuestion(
          {
            hostId,
            agentId: targetAgentId,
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
            if (!cancelByEntryId.has(entryId)) return;
            switch (ev.kind) {
              case "session_meta": {
                warmByScope.delete(scope);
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
                invalidatePreview();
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
                finish();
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
        if (!reqId) return;
        if (cancelled) {
          interrupt(reqId);
        } else if (cancelByEntryId.has(entryId)) {
          requestId = reqId;
          patchEntry((e) => ({ ...e, requestId: reqId }));
        }
      } catch (err) {
        if (!cancelByEntryId.has(entryId)) return;
        finish();
        patchEntry((e) => ({ ...e, status: "error", error: String(err) }));
      }
    },
  };
}
