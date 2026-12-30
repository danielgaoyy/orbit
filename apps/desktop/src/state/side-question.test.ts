import assert from "node:assert/strict";
import { after, before, it, type TestContext } from "node:test";
import { fileURLToPath } from "node:url";
import { createServer, type ViteDevServer } from "vite";
import { promoteDraftSidePanelScope } from "./side-panel-scope.ts";
import type { OrbitStoreContext } from "./store-runtime.ts";
import type { OrbitUiState } from "./store-types.ts";

type Ask = typeof import("../lib/orbit-ipc.ts").orbitIpc.askSideQuestion;
type Emit = Parameters<Ask>[1];

let server: ViteDevServer;
let orbitIpc: typeof import("../lib/orbit-ipc.ts").orbitIpc;
let createSlice: typeof import("./slices/side-question-slice.ts").createSideQuestionSlice;
let initialState: typeof import("./store-helpers.ts").createDefaultInitialState;

before(async () => {
  server = await createServer({
    root: fileURLToPath(new URL("../..", import.meta.url)),
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
  orbitIpc = (await server.ssrLoadModule("/src/lib/orbit-ipc.ts")).orbitIpc;
  initialState = (await server.ssrLoadModule("/src/state/store-helpers.ts")).createDefaultInitialState;
  createSlice = (await server.ssrLoadModule("/src/state/slices/side-question-slice.ts")).createSideQuestionSlice;
});

after(async () => { await server?.close(); });

const target = { hostId: "h1", agentId: "a1", cwd: "/repo ", threadKey: "t1" };
const scope = "h1::a1::sq:t1";

function setup(onChange?: () => void) {
  const state = initialState({}, "system", "light", {
    composerDrafts: {}, slashDirectives: {}, inlineMentions: {}, contextItems: {},
    pastedAttachments: {}, diffQuotes: {}, sideQuestionDrafts: {},
  });
  const tabId = "tab:side_question:t1";
  state.selectedHostId = target.hostId;
  state.selectedAgentId = target.agentId;
  state.isDraftNewSession = false;
  state.selectedWorkspaceCwd = target.cwd;
  state.sidePanelOpen = true;
  state.activeSidePanelTabId = tabId;
  state.sidePanelTabs = [{
    id: tabId, kind: "side_question", title: "Side Question",
    ...target, sideQuestionThreadKey: target.threadKey,
  }];
  state.fleet.hosts = ["h1", "h2"].map((host_id) => ({
    host_id, connection_state: "online_direct", supports_rich_side_sessions: true,
  } as OrbitUiState["fleet"]["hosts"][number]));
  let current = state;
  const actions = {};
  const ctx = {
    actions,
    getState: () => current,
    setState: (update: (s: OrbitUiState) => OrbitUiState) => {
      const prev = current;
      current = update(current);
      if (current !== prev) onChange?.();
    },
    draftPersistence: { flushNow() {} },
    notifyToast() {},
  };
  const slice = createSlice(ctx as unknown as OrbitStoreContext);
  Object.assign(actions, slice);
  const submit = () => slice.submitSideQuestion("question", {
    ...target, workspaceCwd: target.cwd, scopeKey: scope, isDraftNewSession: false,
  });
  return { ...ctx, ...slice, actions: actions as typeof slice, submit };
}

it("sends the scoped parent even before the host detail or stage has loaded", async (t) => {
  const store = setup();
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async (..._args: Parameters<Ask>) => "req");
  await store.submit();
  const [request] = ask.mock.calls[0].arguments;
  assert.equal(request.agentId, target.agentId);
  assert.equal(request.cwd, target.cwd);
  assert.equal(request.threadKey, target.threadKey);
  await store.submitSideQuestion("draft", {
    hostId: target.hostId, workspaceCwd: target.cwd, isDraftNewSession: true, agentId: null,
  });
  assert.equal(ask.mock.calls[1].arguments[0].agentId, null);
});

function mockStream(t: TestContext, start?: (emit: Emit) => void): Emit {
  let emit!: Emit;
  const ask: Ask = async (_input, callback) => {
    emit = callback;
    start?.(emit);
    return "req";
  };
  t.mock.method(orbitIpc, "askSideQuestion", ask);
  return (event) => emit(event);
}

it("keeps a cancelled answer terminal when the request ID arrives later", async (t) => {
  const store = setup();
  const cancel = t.mock.method(orbitIpc, "cancelSideQuestion", async () => {});
  const emit = mockStream(t);
  const pending = store.submit();
  emit({ kind: "delta", request_id: "req", text_delta: "partial" });
  store.cancelSideQuestion(scope);
  await pending;
  store.cancelSideQuestion(scope);
  assert.equal(cancel.mock.callCount(), 1);
  assert.deepEqual(cancel.mock.calls[0].arguments, ["h1", "req"]);
  const cancelled = store.getState();
  assert.equal(cancelled.sideQuestionsByScope[scope][0].status, "cancelled");
  assert.equal(cancelled.sideQuestionsByScope[scope][0].answer, "partial");
  emit({ kind: "delta", request_id: "req", text_delta: "late" });
  emit({ kind: "done", request_id: "req", full_text: "late", error: null });
  assert.equal(store.getState().sideQuestionsByScope[scope][0].status, "cancelled");
  assert.equal(store.getState(), cancelled);
});

it("does not register or restart a finished stream on late acknowledgement", async (t) => {
  const store = setup();
  const emit = mockStream(t, (send) => {
    send({ kind: "done", request_id: "req", full_text: "", error: null });
  });
  await store.submit();
  const finished = store.getState();
  assert.equal(finished.sideQuestionsByScope[scope][0].requestId, null);
  emit({ kind: "delta", request_id: "req", text_delta: "late" });
  assert.equal(store.getState(), finished);
});

it("refresh interrupts an acknowledged stream once and retains its partial answer", async (t) => {
  const store = setup();
  const emit = mockStream(t);
  const cancel = t.mock.method(orbitIpc, "cancelSideQuestion", async () => {});
  t.mock.method(orbitIpc, "resetSideQuestionThread", async () => {});
  t.mock.method(store.actions, "warmSideQuestionSession", async () => {});
  await store.submit();
  emit({ kind: "delta", request_id: "req", text_delta: "partial" });
  await store.resetSideQuestionThread(false, scope, target);
  store.cancelSideQuestion(scope);
  emit({ kind: "delta", request_id: "req", text_delta: "late" });
  const [entry] = store.getState().sideQuestionsByScope[scope];
  assert.equal(entry.status, "cancelled");
  assert.equal(entry.answer, "partial");
  assert.equal(cancel.mock.callCount(), 1);
});

function history(id: string): NonNullable<Awaited<ReturnType<typeof orbitIpc.getSideQuestionThread>>> {
  return {
    scope_key: "agent:a1::t1", side_thread_id: id, cwd: target.cwd,
    strategy: "context_snapshot", warm: false, provider: "claude_code",
    synced_parent_seq: 10, parent_latest_seq: 11, updated_at_ms: 123,
    entries: [{
      entry_id: id, seq: 1, question: "previous", answer: "saved", provider: "claude_code",
      provider_label: "Claude", status: "done", strategy: "context_snapshot",
      synced_parent_seq: 10, created_at_ms: 100, updated_at_ms: 123,
    }],
  };
}

it("ignores a history read that returns after clearing and allows an immediate reopen", async (t) => {
  const store = setup();
  let resolve!: (value: ReturnType<typeof history>) => void;
  const first = new Promise<ReturnType<typeof history>>((done) => { resolve = done; });
  let calls = 0;
  t.mock.method(orbitIpc, "getSideQuestionThread", async () => ++calls === 1 ? first : history("new"));
  t.mock.method(orbitIpc, "resetSideQuestionThread", async () => {});
  const pending = store.hydrateSideQuestionThread(scope, target);
  await store.resetSideQuestionThread(true, scope, target);
  await store.hydrateSideQuestionThread(scope, target);
  resolve(history("cleared"));
  await pending;
  assert.equal(store.getState().sideQuestionMetaByScope[scope].sideThreadId, "new");
  assert.deepEqual(store.getState().sideQuestionsByScope[scope].map((e) => e.id), ["new"]);
});

it("loads prior history without losing a turn completed after the read started", async (t) => {
  const store = setup();
  let resolve!: (value: ReturnType<typeof history>) => void;
  const first = new Promise<ReturnType<typeof history>>((done) => { resolve = done; });
  t.mock.method(orbitIpc, "getSideQuestionThread", () => first);
  const emit = mockStream(t);
  const pending = store.hydrateSideQuestionThread(scope, target);
  await store.submit();
  emit({
    kind: "session_meta", request_id: "req", scope_key: "agent:a1::t1", side_thread_id: "current",
    entry_id: store.getState().sideQuestionsByScope[scope][0].id, strategy: "context_snapshot",
    synced_parent_seq: 32, parent_latest_seq: 33, cache_eligible: false, effective_provider: "claude_code",
  });
  emit({ kind: "done", request_id: "req", full_text: "current answer", error: null,
    blocks: [{ kind: "paragraph", spans: [] }] });
  resolve(history("old"));
  await pending;
  assert.deepEqual(store.getState().sideQuestionsByScope[scope].map((e) => e.answer), ["saved", "current answer"]);
  assert.equal(store.getState().sideQuestionMetaByScope[scope].syncedParentSeq, 32);
});

it("targets the side tab's host, parent and directory when changing its model", async (t) => {
  const store = setup();
  store.setState((s) => ({
    ...s, selectedHostId: "h2", selectedAgentId: "a2", selectedWorkspaceCwd: "/other",
  }));
  const warm = t.mock.method(orbitIpc, "warmSideSession");
  store.setSideQuestionModelOverride({ provider: "pi", model: "model-a" }, scope);
  const [request] = warm.mock.calls[0].arguments;
  assert.equal(request.hostId, "h1");
  assert.equal(request.agentId, "a1");
  assert.equal(request.cwd, "/repo ");
  assert.equal(request.threadKey, "t1");
  assert.equal(request.model, "model-a");
});

it("prewarms the latest options and ignores slow replies from prior workers", async (t) => {
  const store = setup();
  const reply = { warm: true, scope_key: "agent:a1::t1", strategy: "context_snapshot" as const, synced_parent_seq: 10 };
  let release!: () => void;
  const gate = new Promise<void>((done) => { release = done; });
  let calls = 0;
  t.mock.method(orbitIpc, "warmSideSession", async () => {
    if (++calls === 1) await gate;
    return reply;
  });
  const a = store.warmSideQuestionSession(scope, { ...target, model: "slow" });
  await store.warmSideQuestionSession(scope, { ...target, model: "current" });
  release();
  await a;
  assert.equal(store.getState().sideQuestionMetaByScope[scope].model, "current");
  const opts = { ...target, model: "current", fastMode: true };
  await store.warmSideQuestionSession(scope, opts);
  await store.warmSideQuestionSession(scope, opts);
  assert.equal(calls, 3);
  await store.warmSideQuestionSession(scope, { ...opts, cwd: "/next" });
  assert.equal(calls, 4);
});

it("does not restore old worker metadata after the thread is cleared", async (t) => {
  const store = setup();
  let release!: () => void;
  const gate = new Promise<void>((done) => { release = done; });
  t.mock.method(orbitIpc, "warmSideSession", async () => {
    await gate;
    return { warm: true, scope_key: "agent:a1::t1", strategy: "context_snapshot", synced_parent_seq: 10 };
  });
  t.mock.method(orbitIpc, "resetSideQuestionThread", async () => {});
  const pending = store.warmSideQuestionSession(scope, target);
  await store.resetSideQuestionThread(true, scope, target);
  release();
  await pending;
  assert.equal(store.getState().sideQuestionMetaByScope[scope], undefined);
});

it("keeps the first question sent while a clear is waiting for its reply", async (t) => {
  const store = setup();
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async (..._args: Parameters<Ask>) => "req");
  t.mock.method(orbitIpc, "resetSideQuestionThread", async () => {});
  await store.submit();
  t.mock.method(orbitIpc, "cancelSideQuestion", async () => {});
  const clearing = store.resetSideQuestionThread(true, scope, target);
  const next = store.submitSideQuestion("new", {
    ...target, scopeKey: scope, isDraftNewSession: false, workspaceCwd: target.cwd,
  });
  assert.equal(ask.mock.callCount(), 1);
  await Promise.all([clearing, next]);
  assert.deepEqual(store.getState().sideQuestionsByScope[scope]?.map((e) => e.question), ["new"]);
  assert.equal(ask.mock.calls[1].arguments[0].forceFreshFork, true);
  assert.equal(store.getState().sidePanelTabs[0].title, "new");
});

it("clearing a background thread leaves a same-key tab on another host alone", async (t) => {
  const store = setup();
  t.mock.method(orbitIpc, "resetSideQuestionThread", async () => {});
  store.setState((s) => ({
    ...s, selectedHostId: "h2", selectedAgentId: "a2",
    sidePanelTabs: s.sidePanelTabs.map((tab) => ({ ...tab, hostId: "h2", agentId: "a2", title: "keep" })),
  }));
  await store.resetSideQuestionThread(true, scope, target);
  assert.equal(store.getState().sidePanelTabs[0].title, "keep");
});

it("cancels a queued turn and skips obsolete warming on a second reset", async (t) => {
  const store = setup();
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async () => "req");
  const reset = t.mock.method(orbitIpc, "resetSideQuestionThread", async () => {});
  const warm = t.mock.method(store.actions, "warmSideQuestionSession", async () => {});
  const refresh = store.resetSideQuestionThread(false, scope, target);
  const queued = store.submit();
  const clear = store.resetSideQuestionThread(true, scope, target);
  assert.equal(reset.mock.callCount(), 1);
  await Promise.all([refresh, queued, clear]);
  assert.equal(reset.mock.callCount(), 2);
  assert.equal(warm.mock.callCount(), 0);
  assert.equal(ask.mock.callCount(), 0);
  assert.equal(store.getState().sideQuestionsByScope[scope], undefined);
});

it("refreshes the promoted host without taking focus back from a new selection", async (t) => {
  const store = setup();
  const select = t.mock.fn();
  const reload = t.mock.fn(async () => {});
  Object.assign(store.actions, { selectAgent: select, reloadHostDetail: reload });
  t.mock.method(orbitIpc, "promoteSideQuestionToSession", async () => ({ agent: { agent_id: "new" } }));
  const opts = { ...target, scopeOverride: scope };
  const pending = store.promoteSideQuestionToSession(opts);
  store.setState((s) => ({ ...s, selectedHostId: "h2", selectedAgentId: "a2" }));
  assert.equal(await pending, "new");
  assert.deepEqual(reload.mock.calls[0].arguments, ["h1", true]);
  assert.equal(select.mock.callCount(), 0);

  store.setState((s) => ({ ...s, selectedHostId: "h1", selectedAgentId: "a1" }));
  assert.equal(await store.promoteSideQuestionToSession(opts), "new");
  assert.deepEqual(select.mock.calls[0].arguments, ["h1", "new"]);
});

function legacyStore() {
  const store = setup();
  store.setState((s) => ({
    ...s,
    fleet: { ...s.fleet, hosts: s.fleet.hosts.map((host) => ({ ...host, supports_rich_side_sessions: false })) },
  }));
  return store;
}

it("preserves the next draft and its attachments during legacy context collection", async (t) => {
  const store = legacyStore();
  t.mock.method(orbitIpc, "buildSideQuestionContext", async () => "legacy context");
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async (..._args: Parameters<Ask>) => "req");
  store.addSideQuestionAttachment({ path: "first" }, scope);
  const pending = store.submit();
  store.setSideQuestionDraft("next", scope);
  store.addSideQuestionAttachment({ path: "second" }, scope);
  store.addSideQuestionQuote({ label: "second", content: "quote" }, scope);
  await pending;
  const [request] = ask.mock.calls[0].arguments;
  assert.equal(request.contextSummary, "legacy context");
  assert.deepEqual(request.attachments, [{ path: "first" }]);
  assert.equal(store.getState().sideQuestionDrafts[scope], "next");
  assert.deepEqual(store.getState().sideQuestionAttachmentsByScope[scope], [{ path: "second" }]);
  assert.equal(store.getState().sideQuestionQuotesByScope[scope][0].content, "quote");
});

it("does not start a legacy request cleared during context collection", async (t) => {
  const store = legacyStore();
  t.mock.method(orbitIpc, "buildSideQuestionContext", async () => "legacy context");
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async () => "req");
  const pending = store.submit();
  await store.resetSideQuestionThread(true, scope, target);
  await pending;
  assert.equal(ask.mock.callCount(), 0);
  assert.equal(store.getState().sideQuestionsByScope[scope], undefined);
});

it("a background submission cannot rename another host's tab", async (t) => {
  const store = setup();
  mockStream(t);
  store.setState((s) => ({
    ...s, selectedHostId: "h2", selectedAgentId: "a2",
    sidePanelTabs: s.sidePanelTabs.map((tab) => ({ ...tab, hostId: "h2", agentId: "a2" })),
  }));
  await store.submit();
  assert.equal(store.getState().sidePanelTabs[0].title, "Side Question");
});

it("prewarms the complete IPv6 host ID for both sessions and drafts", async (t) => {
  const store = setup();
  const hostId = "host:ipv6:2001:db8::2";
  store.setState((s) => ({
    ...s,
    fleet: { ...s.fleet, hosts: [{ ...s.fleet.hosts[0], host_id: hostId }] },
  }));
  const warm = t.mock.method(orbitIpc, "warmSideSession");
  await store.warmSideQuestionSession(hostId + "::a1::sq:t1");
  await store.warmSideQuestionSession("draft::" + hostId + "::sq:t1");
  assert.deepEqual(warm.mock.calls.map(({ arguments: [p] }) => [p.hostId, p.agentId, p.threadKey]),
    [[hostId, "a1", "t1"], [hostId, null, "t1"]]);
});

it("uses the same model options for prewarming and asking, preserving explicit defaults", async (t) => {
  const store = setup();
  store.setState((s) => ({
    ...s, draftAcpAgentId: "inherited", draftModels: { ...s.draftModels, acp: "inherited" },
    draftFastMode: true, draftEffort: "high",
  }));
  const warm = t.mock.method(orbitIpc, "warmSideSession");
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async (..._args: Parameters<Ask>) => "req");
  store.setSideQuestionModelOverride({ provider: "acp", model: null, acpAgentId: "custom", fastMode: false }, scope);
  await store.submit();
  for (const request of [warm.mock.calls[0].arguments[0], ask.mock.calls[0].arguments[0]]) {
    assert.equal(request.provider, "acp");
    assert.equal(request.model, null);
    assert.equal(request.acpAgentId, "custom");
    assert.equal(request.effort, null);
    assert.equal(request.fastMode, false);
  }
  await store.warmSideQuestionSession(scope, { ...target, acpAgentId: null, model: "specific", fastMode: null });
  const [custom] = warm.mock.calls[1].arguments;
  assert.equal(custom.model, "specific");
  assert.equal(custom.acpAgentId, null);
  assert.equal(custom.fastMode, null);

  await store.submitSideQuestion("from composer", {
    ...target, isDraftNewSession: true, agentId: null, workspaceCwd: "/draft",
    draftProvider: "acp", draftModels: { acp: "captured" }, draftAcpAgentId: null,
  });
  const [draft] = ask.mock.calls[1].arguments;
  assert.equal(draft.model, "captured");
  assert.equal(draft.acpAgentId, null);
  assert.equal(draft.fastMode, true);
  assert.equal(draft.effort, "high");
});

it("keeps the active stream through draft promotion and history insertion", async (t) => {
  let changes = 0;
  const store = setup(() => changes++);
  const emit = mockStream(t);
  const draft = "draft::h1::sq:t1";
  await store.submitSideQuestion("draft", {
    ...target, scopeKey: draft, workspaceCwd: "/repo", agentId: null, isDraftNewSession: true,
  });
  const [live] = store.getState().sideQuestionsByScope[draft];
  const other = "h2::a1::sq:t1";
  store.setState((s) => ({
    ...s, sideQuestionsByScope: { [other]: [{ ...live }], ...s.sideQuestionsByScope },
  }));
  store.setState((s) => promoteDraftSidePanelScope(s, "h1", "a1"));
  store.setState((s) => ({
    ...s, sideQuestionsByScope: {
      ...s.sideQuestionsByScope,
      [scope]: [{ ...live, id: "prior", status: "done" }, ...s.sideQuestionsByScope[scope]],
    },
  }));
  changes = 0;
  emit({
    kind: "session_meta", request_id: "req", scope_key: "agent:a1::t1", side_thread_id: "current",
    entry_id: live.id, strategy: "context_snapshot", synced_parent_seq: 32,
    parent_latest_seq: 33, cache_eligible: false, effective_provider: "pi",
  });
  assert.equal(store.getState().sideQuestionMetaByScope[other], undefined);
  assert.equal(store.getState().sideQuestionMetaByScope[scope].syncedParentSeq, 32);
  assert.equal(changes, 1);
  emit({ kind: "delta", request_id: "req", text_delta: "new" });
  assert.deepEqual(store.getState().sideQuestionsByScope[scope].map((e) => e.answer), ["", "new"]);
  assert.equal(store.getState().sideQuestionsByScope[other][0].answer, "");
});

it("leaves store subscribers alone for duplicate write notices", async (t) => {
  const store = setup();
  const emit = mockStream(t);
  await store.submit();
  const notice = { tool_name: "edit", reason: "read only" };
  emit({ kind: "write_blocked", request_id: "req", notice });
  const state = store.getState();
  assert.deepEqual(state.sideQuestionsByScope[scope][0].writeBlocks, [notice]);
  emit({ kind: "write_blocked", request_id: "req", notice: { ...notice } });
  assert.ok(store.getState() === state);
});

it("cancelling a restored entry with a matching ID cannot stop a live turn elsewhere", async (t) => {
  const store = setup();
  const emit = mockStream(t);
  const cancel = t.mock.method(orbitIpc, "cancelSideQuestion", async () => {});
  await store.submit();
  const other = "h2::a1::sq:t1";
  const [entry] = store.getState().sideQuestionsByScope[scope];
  t.mock.method(orbitIpc, "getSideQuestionThread", async () => {
    const thread = history(entry.id);
    thread.entries[0].status = "streaming";
    return thread;
  });
  await store.hydrateSideQuestionThread(other, { ...target, hostId: "h2" });
  store.cancelSideQuestion(other);
  assert.equal(cancel.mock.callCount(), 0);
  emit({ kind: "delta", request_id: "req", text_delta: "still active" });
  assert.equal(store.getState().sideQuestionsByScope[scope][0].answer, "still active");
  store.cancelSideQuestion(scope);
  assert.equal(cancel.mock.callCount(), 1);
  assert.deepEqual(cancel.mock.calls[0].arguments, ["h1", "req"]);
});

it("combines thinking, step updates, native blocks and usage in the final answer", async (t) => {
  const store = setup();
  const emit = mockStream(t);
  const preview = t.mock.method(orbitIpc, "parseMarkdownPreview", async () => []);
  await store.submit();
  const step = { step_id: "step", kind: "read" as const, label: "Read", path: "/repo/file" };
  emit({ kind: "thinking_delta", request_id: "req", text_delta: "one" });
  emit({ kind: "thinking_delta", request_id: "req", text_delta: " two" });
  emit({ kind: "step_started", request_id: "req", step: { ...step, status: "running" } });
  emit({ kind: "step_updated", request_id: "req",
    step: { step_id: "step", kind: "read", label: "Ready", status: "completed" } });
  emit({ kind: "delta", request_id: "req", text_delta: "first" });
  const blocks = [{ kind: "paragraph" as const, spans: [] }];
  emit({ kind: "blocks", request_id: "req", blocks });
  emit({ kind: "done", request_id: "req", full_text: "final", error: null,
    usage: { output_tokens: 5 }, blocks });
  const [entry] = store.getState().sideQuestionsByScope[scope];
  assert.equal(entry.thinking, "one two");
  assert.deepEqual(entry.steps, [{ ...step, label: "Ready", status: "completed" }]);
  assert.equal(entry.answer, "final");
  assert.deepEqual(entry.blocks, blocks);
  assert.equal(entry.usage?.output_tokens, 5);
  assert.equal(preview.mock.callCount(), 0);
});

it("preserves legacy-host and unsynced side-question history across cap overflow while evicting persisted rich caches", async (t) => {
  const store = setup();
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async (..._args: Parameters<Ask>) => "req");

  // Add a legacy daemon host without rich side-session persistence.
  store.setState((s) => ({
    ...s,
    fleet: {
      ...s.fleet,
      hosts: [
        ...s.fleet.hosts,
        {
          host_id: "h_legacy",
          connection_state: "online_direct",
          supports_rich_side_sessions: false,
        } as OrbitUiState["fleet"]["hosts"][number],
      ],
    },
  }));

  const legacyScope = "h_legacy::a_leg::sq:t1";
  const unsyncedScope = "h1::a_unsynced::sq:t1";
  const seedByScope: OrbitUiState["sideQuestionsByScope"] = {
    [legacyScope]: [
      {
        id: "leg_1",
        question: "Legacy question 1?",
        answer: "Legacy answer 1.",
        blocks: [],
        error: null,
        providerLabel: "Claude Code",
        status: "done",
        createdAtMs: 1,
      },
    ],
    [unsyncedScope]: [
      {
        id: "unsync_1",
        question: "Unsynced local question?",
        answer: "Unsynced local answer.",
        blocks: [],
        error: null,
        providerLabel: "Claude Code",
        status: "done",
        createdAtMs: 2,
      },
    ],
  };
  const seedMeta: OrbitUiState["sideQuestionMetaByScope"] = {
    [unsyncedScope]: {
      sideThreadId: null,
      strategy: "context_snapshot",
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
  };
  // Seed 48 persisted idle rich-host scopes on `h1` (oldest recoverable scopes).
  for (let i = 0; i < 48; i += 1) {
    const k = `h1::a_rich_${i}::sq:t1`;
    seedByScope[k] = [
      {
        id: `rich_${i}`,
        question: `Q${i}`,
        answer: `A${i}`,
        blocks: [],
        error: null,
        providerLabel: "Claude Code",
        status: "done",
        createdAtMs: 10 + i,
      },
    ];
    seedMeta[k] = {
      sideThreadId: `st_${i}`,
      strategy: "native_fork",
      syncedParentSeq: 10,
      parentLatestSeq: 10,
      warm: false,
      cacheEligible: true,
      provider: "claude_code",
      acpAgentId: null,
      model: null,
      effort: null,
      hydrated: true,
    };
  }
  store.setState((s) => ({
    ...s,
    sideQuestionsByScope: seedByScope,
    sideQuestionMetaByScope: seedMeta,
  }));

  // Overflow cap by submitting a new side question on `h1`.
  await store.submitSideQuestion("Overflow trigger", {
    hostId: "h1",
    agentId: "a_overflow",
    workspaceCwd: "/repo",
    threadKey: "t1",
    scopeKey: "h1::a_overflow::sq:t1",
    isDraftNewSession: false,
  });

  const after = store.getState();
  // Legacy host history & unsynced local-only scope MUST survive!
  assert.equal(after.sideQuestionsByScope[legacyScope]?.length, 1);
  assert.equal(after.sideQuestionsByScope[legacyScope][0].answer, "Legacy answer 1.");
  assert.equal(after.sideQuestionsByScope[unsyncedScope]?.length, 1);
  // Oldest persisted rich-host scope WAS evicted along with its cached meta.
  assert.equal(after.sideQuestionsByScope["h1::a_rich_0::sq:t1"], undefined);
  assert.equal(after.sideQuestionMetaByScope["h1::a_rich_0::sq:t1"], undefined);

  // Reopen and ask a follow-up on the legacy host -> `legacyContext()` MUST still carry prior Q&A!
  await store.submitSideQuestion("Follow-up on legacy?", {
    hostId: "h_legacy",
    agentId: "a_leg",
    workspaceCwd: "/legacy-repo",
    threadKey: "t1",
    scopeKey: legacyScope,
    isDraftNewSession: false,
  });
  const legacyReq = ask.mock.calls.at(-1)?.arguments[0];
  assert.ok(legacyReq, "legacy follow-up request must be dispatched");
  assert.match(
    legacyReq.contextSummary ?? "",
    /Legacy question 1\?/,
    "legacyContext() must include prior Q&A question after cap overflow",
  );
  assert.match(
    legacyReq.contextSummary ?? "",
    /Legacy answer 1\./,
    "legacyContext() must include prior Q&A answer after cap overflow",
  );
});

it("never forces a fresh daemon fork when submitting on an LRU-evicted persisted thread while hydration is delayed", async (t) => {
  const store = setup();
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async (..._args: Parameters<Ask>) => "req");

  // Seed 48 persisted rich-host scopes so `h1::a_rich_0::sq:t1` gets evicted on the 49th submit.
  const evictedScope = "h1::a_rich_0::sq:t1";
  const seedByScope: OrbitUiState["sideQuestionsByScope"] = {};
  const seedMeta: OrbitUiState["sideQuestionMetaByScope"] = {};
  for (let i = 0; i < 48; i += 1) {
    const k = `h1::a_rich_${i}::sq:t1`;
    seedByScope[k] = [
      {
        id: `rich_${i}`,
        question: `Prior Q${i}`,
        answer: `Prior A${i}`,
        blocks: [],
        error: null,
        providerLabel: "Claude Code",
        status: "done",
        createdAtMs: 10 + i,
      },
    ];
    seedMeta[k] = {
      sideThreadId: `st_${i}`,
      strategy: "native_fork",
      syncedParentSeq: 10,
      parentLatestSeq: 10,
      warm: true,
      cacheEligible: true,
      provider: "claude_code",
      acpAgentId: null,
      model: null,
      effort: null,
      hydrated: true,
    };
  }
  store.setState((s) => ({
    ...s,
    sideQuestionsByScope: seedByScope,
    sideQuestionMetaByScope: seedMeta,
  }));

  // Trigger cap overflow so `evictedScope` and its cached meta are evicted.
  await store.submitSideQuestion("Overflow", {
    hostId: "h1",
    agentId: "a_overflow",
    workspaceCwd: "/repo",
    threadKey: "t1",
    scopeKey: "h1::a_overflow::sq:t1",
    isDraftNewSession: false,
  });
  assert.equal(store.getState().sideQuestionsByScope[evictedScope], undefined);
  assert.equal(store.getState().sideQuestionMetaByScope[evictedScope], undefined);

  // Start delayed re-hydration for the evicted scope, and immediately submit a follow-up BEFORE hydrate returns.
  let resolveHydrate!: (val: Awaited<ReturnType<typeof orbitIpc.getSideQuestionThread>>) => void;
  t.mock.method(
    orbitIpc,
    "getSideQuestionThread",
    () =>
      new Promise<Awaited<ReturnType<typeof orbitIpc.getSideQuestionThread>>>((resolve) => {
        resolveHydrate = resolve;
      }),
  );
  const hydratePromise = store.hydrateSideQuestionThread(evictedScope, {
    hostId: "h1",
    agentId: "a_rich_0",
    cwd: "/repo",
    threadKey: "t1",
  });
  await store.submitSideQuestion("Immediate follow-up", {
    hostId: "h1",
    agentId: "a_rich_0",
    workspaceCwd: "/repo",
    threadKey: "t1",
    scopeKey: evictedScope,
    isDraftNewSession: false,
  });

  const followUpReq = ask.mock.calls.at(-1)?.arguments[0];
  assert.ok(followUpReq, "follow-up request must be sent");
  assert.equal(
    followUpReq.forceFreshFork,
    false,
    "submitting on an evicted persisted thread must NOT send forceFreshFork=true and cancel the warm daemon worker",
  );

  // Now complete the delayed hydrate -> prior history AND in-flight follow-up are BOTH preserved!
  resolveHydrate({
    scope_key: "agent:a_rich_0::t1",
    cwd: "/repo",
    side_thread_id: "st_0",
    strategy: "native_fork",
    synced_parent_seq: 10,
    parent_latest_seq: 10,
    updated_at_ms: 10,
    warm: true,
    provider: "claude_code",
    acp_agent_id: null,
    model: null,
    effort: null,
    entries: [
      {
        entry_id: "rich_0",
        seq: 1,
        question: "Prior Q0",
        answer: "Prior A0",
        blocks: [],
        thinking: "",
        steps: [],
        write_blocks: [],
        attachments: [],
        quotes: [],
        status: "done",
        error: null,
        created_at_ms: 10,
        updated_at_ms: 10,
        provider: "claude_code",
        provider_label: "Claude Code",
        strategy: "native_fork",
        synced_parent_seq: 10,
        acp_agent_id: null,
        model: null,
        usage: null,
      },
    ],
  });
  await hydratePromise;
  const restoredQuestions = store
    .getState()
    .sideQuestionsByScope[evictedScope]?.map((e) => e.question);
  assert.deepEqual(restoredQuestions, ["Prior Q0", "Immediate follow-up"]);
});

it("never sends forceFreshFork=true on direct submit after 600+ persisted thread evictions without pre-hydrating", async (t) => {
  const store = setup();
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async (..._args: Parameters<Ask>) => "req");
  t.mock.method(
    orbitIpc,
    "getSideQuestionThread",
    async (_hostId: string, agentId: string | null, cwd: string, threadKey?: string | null) => ({
      scope_key: `agent:${agentId}::${threadKey ?? "t1"}`,
      cwd,
      side_thread_id: `st_${agentId}`,
      strategy: "native_fork" as const,
      synced_parent_seq: 10,
      parent_latest_seq: 10,
      updated_at_ms: 10,
      warm: true,
      provider: "claude_code" as const,
      acp_agent_id: null,
      model: null,
      effort: null,
      entries: [
        {
          entry_id: `e_${agentId}`,
          seq: 1,
          question: `Q ${agentId}`,
          answer: `A ${agentId}`,
          blocks: [],
          thinking: "",
          steps: [],
          write_blocks: [],
          attachments: [],
          quotes: [],
          status: "done" as const,
          error: null,
          created_at_ms: 10,
          updated_at_ms: 10,
          provider: "claude_code" as const,
          provider_label: "Claude Code",
          strategy: "native_fork" as const,
          synced_parent_seq: 10,
          acp_agent_id: null,
          model: null,
          usage: null,
        },
      ],
    }),
  );

  // Hydrate 600 persisted rich-host threads, evicting earliest entries far beyond any bounded tombstone.
  for (let i = 0; i < 600; i += 1) {
    const aid = `a_churn_${i}`;
    await store.hydrateSideQuestionThread(`h1::${aid}::sq:t1`, {
      hostId: "h1",
      agentId: aid,
      cwd: "/repo",
      threadKey: "t1",
    });
  }

  const earliestScope = "h1::a_churn_0::sq:t1";
  assert.equal(store.getState().sideQuestionsByScope[earliestScope], undefined);
  assert.equal(store.getState().sideQuestionMetaByScope[earliestScope], undefined);

  // Submit directly to the evicted earliest thread WITHOUT pre-calling `hydrateSideQuestionThread`.
  await store.submitSideQuestion("Follow-up after 600 evictions", {
    hostId: "h1",
    agentId: "a_churn_0",
    workspaceCwd: "/repo",
    threadKey: "t1",
    scopeKey: earliestScope,
    isDraftNewSession: false,
  });

  const req = ask.mock.calls.at(-1)?.arguments[0];
  assert.ok(req);
  assert.equal(
    req.forceFreshFork,
    false,
    "evicted persisted thread must never infer non-existence from missing cache and force a fresh fork",
  );
});
