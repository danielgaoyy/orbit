import assert from "node:assert/strict";
import { after, before, it, type TestContext } from "node:test";
import { fileURLToPath } from "node:url";
import { createServer, type ViteDevServer } from "vite";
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

function setup() {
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
    setState: (update: (s: OrbitUiState) => OrbitUiState) => { current = update(current); },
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
