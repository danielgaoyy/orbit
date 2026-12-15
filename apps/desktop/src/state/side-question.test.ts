import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { fileURLToPath } from "node:url";
import { createServer, type ViteDevServer } from "vite";
import type { OrbitStoreContext } from "./store-runtime.ts";
import type { OrbitUiState } from "./store-types.ts";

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
  return { ...ctx, ...slice, submit };
}

it("sends the scoped parent even before the host detail or stage has loaded", async (t) => {
  const store = setup();
  const ask = t.mock.method(orbitIpc, "askSideQuestion", async (..._args: Parameters<typeof orbitIpc.askSideQuestion>) => "req");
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
