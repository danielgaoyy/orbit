import {
  orbitIpc,
  type SideQuestionStepRecord,
  type SideQuestionStreamEvent,
} from "@/lib/orbit-ipc";
import type { OrbitStoreContext } from "./store-runtime";
import type { SideQuestionEntry, SideQuestionScopeMeta } from "./store-types";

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

type SideQuestionRequest = Parameters<typeof orbitIpc.askSideQuestion>[0];

interface StreamOptions {
  scope: string;
  newEntry: SideQuestionEntry;
  initialIndex: number;
  setState: OrbitStoreContext["setState"];
  cancelByEntry: WeakMap<SideQuestionEntry, () => void>;
  invalidateWarm: (scope: string) => void;
  reset?: Promise<void>;
  legacyContext?: () => Promise<string>;
}

export async function runSideQuestionStream(
  request: SideQuestionRequest,
  { scope, newEntry, initialIndex, setState, cancelByEntry, invalidateWarm, reset, legacyContext }: StreamOptions,
): Promise<void> {
  const { hostId, effort } = request;
  const legacy = Boolean(legacyContext);
  let accumText = "";
  let accumThinking = "";
  let receivedNativeBlocks = false;
  let parseTimer: ReturnType<typeof setTimeout> | null = null;
  let parseRevision = 0;
  let deltaRafId: number | null = null;
  let dirtyThinking = false;
  let dirtyAnswer = false;

  // History hydration and draft/optimistic promotion keep the live entry object.
  // Track that object, since persisted IDs can repeat on a different host.
  let activeScope = scope;
  let activeEntry = newEntry;
  let index = initialIndex;
  const patchEntry = (
    mutate: (entry: SideQuestionEntry) => SideQuestionEntry,
    meta?: SideQuestionScopeMeta,
  ) => {
    setState((s) => {
      const entries = s.sideQuestionsByScope;
      if (entries[activeScope]?.[index] !== activeEntry) {
        index = entries[activeScope]?.indexOf(activeEntry) ?? -1;
        if (index < 0) {
          for (const candidate in entries) {
            if (candidate === activeScope) continue;
            index = entries[candidate].indexOf(activeEntry);
            if (index >= 0) {
              activeScope = candidate;
              break;
            }
          }
          if (index < 0) return s;
        }
      }
      const next = mutate(activeEntry);
      if (next === activeEntry && !meta) return s;
      const list = entries[activeScope].slice();
      const cancel = cancelByEntry.get(activeEntry);
      if (cancel) {
        cancelByEntry.delete(activeEntry);
        cancelByEntry.set(next, cancel);
      }
      activeEntry = next;
      list[index] = next;
      return {
        ...s,
        sideQuestionsByScope: { ...entries, [activeScope]: list },
        sideQuestionMetaByScope: meta
          ? { ...s.sideQuestionMetaByScope, [activeScope]: meta }
          : s.sideQuestionMetaByScope,
      };
    });
  };

  const flushPendingTextDeltas = () => {
    if (deltaRafId !== null && typeof window !== "undefined" && typeof window.cancelAnimationFrame === "function") {
      window.cancelAnimationFrame(deltaRafId);
      deltaRafId = null;
    }
    if (!dirtyThinking && !dirtyAnswer) return;
    const applyThinking = dirtyThinking;
    const applyAnswer = dirtyAnswer;
    dirtyThinking = false;
    dirtyAnswer = false;
    patchEntry((e) => ({
      ...e,
      ...(applyThinking ? { thinking: accumThinking } : null),
      ...(applyAnswer ? { answer: accumText, status: "streaming" as const } : null),
    }));
  };

  const scheduleTextDeltaFlush = () => {
    if (typeof window === "undefined" || typeof window.requestAnimationFrame !== "function") {
      flushPendingTextDeltas();
      return;
    }
    if (deltaRafId !== null) return;
    deltaRafId = window.requestAnimationFrame(() => {
      deltaRafId = null;
      if (!cancelByEntry.has(activeEntry)) return;
      flushPendingTextDeltas();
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
    flushPendingTextDeltas();
    cancelByEntry.delete(activeEntry);
    invalidatePreview();
  };
  const interrupt = (id: string) => {
    void orbitIpc.cancelSideQuestion(hostId, id).catch(() => {});
  };
  cancelByEntry.set(activeEntry, () => {
    cancelled = true;
    finish();
    if (requestId) interrupt(requestId);
  });

  const onEvent = (ev: SideQuestionStreamEvent) => {
    if (!cancelByEntry.has(activeEntry)) return;
    switch (ev.kind) {
      case "session_meta": {
        flushPendingTextDeltas();
        invalidateWarm(scope);
        patchEntry((e) => ({
          ...e,
          strategy: ev.strategy,
          syncedParentSeq: ev.synced_parent_seq,
          provider: ev.effective_provider,
          acpAgentId: ev.effective_acp_agent_id ?? e.acpAgentId,
          model: ev.effective_model ?? e.model,
        }), {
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
        });
        if (activeScope !== scope) invalidateWarm(activeScope);
        break;
      }
      case "thinking_delta": {
        accumThinking += ev.text_delta;
        dirtyThinking = true;
        scheduleTextDeltaFlush();
        break;
      }
      case "step_started":
      case "step_updated": {
        flushPendingTextDeltas();
        patchEntry((e) => ({
          ...e,
          steps: upsertSideStep(e.steps, ev.step),
        }));
        break;
      }
      case "write_blocked": {
        flushPendingTextDeltas();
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
        flushPendingTextDeltas();
        patchEntry((e) => ({ ...e, blocks: ev.blocks }));
        break;
      }
      case "delta": {
        accumText += ev.text_delta;
        dirtyAnswer = true;
        scheduleTextDeltaFlush();
        if (!receivedNativeBlocks && legacy) {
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
  };

  try {
    // A clear deletes the remote thread. Start the new turn only after deletion finishes.
    if (reset) await reset;
    if (cancelled) return;
    const contextSummary = legacyContext ? await legacyContext() : "";
    if (cancelled) return;
    const reqId = await orbitIpc.askSideQuestion({ ...request, contextSummary }, onEvent);
    if (!reqId) return;
    if (cancelled) {
      interrupt(reqId);
    } else if (cancelByEntry.has(activeEntry)) {
      requestId = reqId;
      patchEntry((e) => ({ ...e, requestId: reqId }));
    }
  } catch (err) {
    if (!cancelByEntry.has(activeEntry)) return;
    finish();
    patchEntry((e) => ({ ...e, status: "error", error: String(err) }));
  }
}
