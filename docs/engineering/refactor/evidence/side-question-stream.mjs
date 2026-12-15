// Run from the repo root after npm ci in apps/desktop. Write CSV to stdout.
// The two slices share the same Vite runtime, test state and mock transport.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";
import path from "node:path";
import { pathToFileURL } from "node:url";

const root = path.resolve("apps/desktop");
const require = createRequire(path.join(root, "package.json"));
const { createServer } = await import(pathToFileURL(require.resolve("vite")));
const workspace = "/src/state/slices/workspace-slice.ts";
const baseline = execFileSync("git", ["show", "70903798:apps/desktop" + workspace], { encoding: "utf8" });
const server = await createServer({
  root,
  logLevel: "error",
  plugins: [{
    name: "baseline-workspace",
    enforce: "pre",
    load(id) {
      if (id.endsWith(workspace + "?baseline")) return baseline;
    },
  }],
  server: { middlewareMode: true, hmr: false, ws: false, watch: null },
  optimizeDeps: { noDiscovery: true, include: [] },
});

try {
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
  const { createDefaultInitialState } = await server.ssrLoadModule("/src/state/store-helpers.ts");
  const { createWorkspaceSlice } = await server.ssrLoadModule(workspace + "?baseline");
  const { createSideQuestionSlice } = await server.ssrLoadModule("/src/state/slices/side-question-slice.ts");
  const scope = "h1::a1::sq:t1";

  async function replay(createSlice, count, instrument = false) {
    let state = createDefaultInitialState({}, "system", "light", {
      composerDrafts: {}, slashDirectives: {}, inlineMentions: {}, contextItems: {},
      pastedAttachments: {}, diffQuotes: {}, sideQuestionDrafts: {},
    });
    state.fleet.hosts = [{ host_id: "h1", connection_state: "online_direct", supports_rich_side_sessions: true }];
    state.selectedHostId = "h1";
    state.selectedAgentId = "a1";
    state.isDraftNewSession = false;
    state.sidePanelOpen = true;
    state.activeSidePanelTabId = "tab:side_question:t1";
    const store = createSlice({
      getState: () => state,
      setState(update) { state = update(state); },
      draftPersistence: { flushNow() {} },
    });
    let emit;
    orbitIpc.askSideQuestion = async (_, callback) => {
      emit = callback;
      return "req";
    };
    await store.submitSideQuestion("question", {
      hostId: "h1", agentId: "a1", workspaceCwd: "/repo", threadKey: "t1",
      scopeKey: scope, isDraftNewSession: false,
    });

    // Prepend history after the acknowledgement to exercise index invalidation once.
    let reads = 0;
    const past = Array.from({ length: count }, (_, i) => instrument
      ? { get id() { reads++; return String(i); } }
      : { id: String(i) });
    state.sideQuestionsByScope[scope] = [...past, ...state.sideQuestionsByScope[scope]];
    const event = { kind: "delta", request_id: "req", text_delta: "x" };
    const start = process.hrtime.bigint();
    for (let i = 0; i < 1000; i++) emit(event);
    const ns = Number(process.hrtime.bigint() - start);
    assert.equal(state.sideQuestionsByScope[scope].length, count + 1);
    assert.equal(state.sideQuestionsByScope[scope].at(-1).answer, "x".repeat(1000));
    return instrument ? reads : ns;
  }

  console.log("history,trial,before_ns,after_ns");
  for (const n of [8, 128, 512]) {
    const before = () => replay(createWorkspaceSlice, n);
    const after = () => replay(createSideQuestionSlice, n);
    for (let i = -10; i < 100; i++) {
      const pair = i % 2 ? [await before(), await after()] : [await after(), await before()].reverse();
      if (i >= 0) console.log([n, i, ...pair].join(","));
    }
    console.error({
      history: n,
      beforeIdReads: await replay(createWorkspaceSlice, n, true),
      afterIdReads: await replay(createSideQuestionSlice, n, true),
    });
  }
} finally {
  await server.close();
}
