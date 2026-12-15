import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { after, before, it } from "node:test";
import { fileURLToPath } from "node:url";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer, type ViteDevServer } from "vite";
import {
  SIDE_PANEL_MAX_CLOSED_TABS,
  SIDE_PANEL_MAX_SCOPES,
  SIDE_PANEL_STORAGE_KEY,
  applyOpenSidePanelTab,
  applyReopenClosedSidePanelTab,
  collectSideQuestionsForBaseScope,
  dropSidePanelScopes,
  formatSideQuestionTabTitle,
  loadPersistedSidePanelSnapshots,
  normalizeSidePanelSplit,
  parseSideQuestionStateScopeKey,
  promoteDraftSidePanelScope,
  remapOptimisticSidePanelScopes,
  rebindDraftSidePanelCwd,
  removeSubagentTabsFromScopes,
  resolveActiveFileTargetScope,
  resolveCurrentTabScope,
  resolveSidePanelScopeKey,
  savePersistedSidePanelSnapshots,
  serializeSidePanelPersistence,
  sidePanelTabScopeKey,
  sideQuestionStateScopeKey,
  sideQuestionTabId,
  sideQuestionTabStateKey,
  switchSidePanelScope,
} from "./side-panel-scope.ts";
import type { OrbitUiState, SidePanelTab, SideQuestionEntry } from "./store-types.ts";
import {
  clampEffectiveSidePanelWidth,
  resolveWorkspacePaneWidths,
} from "../lib/workspace-layout.ts";

let server: ViteDevServer;
let createDefaultInitialStateFn: typeof import("./store-helpers.ts").createDefaultInitialState;

before(async () => {
  server = await createServer({
    root: fileURLToPath(new URL("../..", import.meta.url)),
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
    plugins: [
      {
        name: "orbit-side-panel-test-ssr-get-server-snapshot",
        transform(code, id) {
          if (id.endsWith("/src/state/orbit-store.ts")) {
            return code.replace(
              "return useSyncExternalStore(subscribe, getSnapshot);",
              "return useSyncExternalStore(subscribe, getSnapshot, getSnapshot);",
            );
          }
          return null;
        },
      },
    ],
  });
  const helpers = await server.ssrLoadModule("/src/state/store-helpers.ts");
  createDefaultInitialStateFn = helpers.createDefaultInitialState;
});

after(async () => {
  await server?.close();
});

function makeHostDetail(hostId: string, agents: Array<Record<string, unknown>>) {
  return {
    revision: 1,
    host: {
      host_id: hostId,
      display_name: hostId,
      connection_state: "online_direct",
      available_providers: ["claude"],
      supports_server_queue: false,
    },
    agents: agents.map((a) => ({
      agent_id: a.agent_id,
      title: a.title ?? a.agent_id,
      provider: a.provider ?? "claude",
      provider_label: a.provider_label ?? "Claude",
      mode: a.mode ?? "default",
      cwd: a.cwd ?? "/repo",
      latest_seq: a.latest_seq ?? 1,
      workspace_id: a.workspace_id ?? "ws-1",
      parent_agent_id: a.parent_agent_id ?? null,
      parent_host_id: a.parent_host_id ?? null,
      archived_at_rfc3339: a.archived_at_rfc3339 ?? null,
      background: false,
      is_unread: false,
      is_awaiting_permission: false,
      status: "idle",
      ...a,
    })),
    workspaces: [
      { workspace_id: "ws-1", title: "Repo", cwd: "/repo", mission_goal: "", archived_at: null },
      { workspace_id: "ws-2", title: "Other", cwd: "/other", mission_goal: "", archived_at: null },
    ],
    discovered_projects: [],
    terminals: [],
    artifacts: [],
    pending_permissions: [],
    provider_subagents: {},
    workspace_boards: {},
    workspace_events: {},
    acp_agents: [],
  };
}

function makeBaseState(overrides: Partial<OrbitUiState> = {}): OrbitUiState {
  const base = createDefaultInitialStateFn(
    {},
    "system",
    "light",
    {
      composerDrafts: {},
      slashDirectives: {},
      inlineMentions: {},
      contextItems: {},
      pastedAttachments: {},
      diffQuotes: {},
      sideQuestionDrafts: {},
    },
  );
  return {
    ...base,
    selectedHostId: "host-a",
    selectedAgentId: "agent-a",
    selectedWorkspaceCwd: "/repo-a",
    isDraftNewSession: false,
    sidePanelScopeKey: "host-a::agent-a",
    hostDetails: {
      "host-a": makeHostDetail("host-a", [
        { agent_id: "agent-a", cwd: "/repo-a", workspace_id: "ws-a" },
        { agent_id: "agent-b", cwd: "/repo-b", workspace_id: "ws-b" },
        {
          agent_id: "child-a1",
          cwd: "/repo-a",
          parent_agent_id: "agent-a",
          parent_host_id: "host-a",
        },
      ]) as never,
      "host-b": makeHostDetail("host-b", [
        { agent_id: "agent-c", cwd: "/repo-c", workspace_id: "ws-c" },
      ]) as never,
    },
    ...overrides,
  };
}

it("isolates per-session side panel state across A -> B -> A with split & active tab preserved", () => {
  let state = makeBaseState();

  // Open Review and a File tab in session A, then split them
  state = applyOpenSidePanelTab(state, {
    id: "tab:review",
    kind: "review",
    title: "Review",
    hostId: "host-a",
    agentId: "agent-a",
    cwd: "/repo-a",
  });
  state = applyOpenSidePanelTab(state, {
    id: "tab:file:host-a::/repo-a::src/a.ts",
    kind: "file",
    title: "a.ts",
    filePath: "src/a.ts",
    hostId: "host-a",
    agentId: "agent-a",
    cwd: "/repo-a",
  });
  state = {
    ...state,
    sidePanelSplit: { secondaryTabId: "tab:review", ratio: 0.4 },
  };
  assert.equal(state.sidePanelOpen, true);
  assert.equal(state.sidePanelTabs.length, 2);
  assert.equal(state.activeSidePanelTabId, "tab:file:host-a::/repo-a::src/a.ts");
  assert.deepEqual(state.sidePanelSplit, { secondaryTabId: "tab:review", ratio: 0.4 });

  // Switch to session B (fresh session) -> starts closed with empty tabs
  const nonceBeforeB = state.sidePanelScopeSwitchNonce;
  state = switchSidePanelScope(state, "host-a::agent-b");
  assert.equal(state.sidePanelScopeKey, "host-a::agent-b");
  assert.equal(state.sidePanelOpen, false);
  assert.equal(state.sidePanelTabs.length, 0);
  assert.equal(state.activeSidePanelTabId, null);
  assert.equal(state.sidePanelSplit, null);
  assert.equal(state.sidePanelScopeSwitchNonce, nonceBeforeB + 1);

  // Open an independent Files tab in session B
  state = applyOpenSidePanelTab(state, {
    id: "tab:files",
    kind: "files",
    title: "Files",
    hostId: "host-a",
    agentId: "agent-b",
    cwd: "/repo-b",
  });
  assert.equal(state.sidePanelOpen, true);
  assert.deepEqual(state.sidePanelTabs.map((t) => t.id), ["tab:files"]);

  // Switch back to A -> exact tabs, active tab, and split are restored
  state = switchSidePanelScope(state, "host-a::agent-a");
  assert.equal(state.sidePanelOpen, true);
  assert.deepEqual(state.sidePanelTabs.map((t) => t.id), [
    "tab:review",
    "tab:file:host-a::/repo-a::src/a.ts",
  ]);
  assert.equal(state.activeSidePanelTabId, "tab:file:host-a::/repo-a::src/a.ts");
  assert.deepEqual(state.sidePanelSplit, { secondaryTabId: "tab:review", ratio: 0.4 });

  // Switch back to B -> B's own panel is still intact
  state = switchSidePanelScope(state, "host-a::agent-b");
  assert.equal(state.sidePanelOpen, true);
  assert.deepEqual(state.sidePanelTabs.map((t) => t.id), ["tab:files"]);
});

it("resolves child subagents to their root parent scope and validates tabs on scope load", () => {
  const state = makeBaseState();
  const childScope = resolveSidePanelScopeKey({
    selectedHostId: "host-a",
    selectedAgentId: "child-a1",
    isDraftNewSession: false,
    hostDetails: state.hostDetails,
  });
  assert.equal(childScope, "host-a::agent-a");

  // Inject an invalid foreign subagent tab and foreign-host peer tab into A's cached snapshot
  const poisoned = makeBaseState({
    sidePanelScopeKey: "host-a::agent-b",
    selectedAgentId: "agent-b",
    sidePanelByScope: {
      "host-a::agent-a": {
        open: true,
        tabs: [
          {
            id: "tab:subagent:foreign",
            kind: "subagent",
            title: "Foreign Child",
            hostId: "host-a",
            parentHostId: "host-a",
            parentAgentId: "agent-b",
            childAgentId: "child-b1",
          },
          {
            id: "tab:peer:host-b::agent-c",
            kind: "peer",
            title: "Other Host Peer",
            hostId: "host-b",
            peerAgentId: "agent-c",
          },
          {
            id: "tab:review",
            kind: "review",
            title: "Review",
            hostId: "host-a",
            agentId: "agent-a",
            cwd: "/repo-a",
          },
        ],
        activeTabId: "tab:subagent:foreign",
        split: { secondaryTabId: "tab:review", ratio: 0.5 },
        userDismissed: false,
        closedTabs: [],
        unseenTabIds: [],
        lastUsedAt: 1000,
      },
    },
  });

  const loaded = switchSidePanelScope(poisoned, "host-a::agent-a");
  assert.deepEqual(loaded.sidePanelTabs.map((t) => t.id), ["tab:review"]);
  assert.equal(loaded.activeSidePanelTabId, "tab:review");
  assert.equal(loaded.sidePanelSplit, null);
  assert.equal(loaded.sidePanelOpen, true);
});

it("promotes draft side panel to the created session and remaps optimistic agent IDs", () => {
  let state = makeBaseState({
    selectedAgentId: null,
    isDraftNewSession: true,
    sidePanelScopeKey: "draft::host-a",
    sideQuestionsByScope: {
      "draft::host-a": [
        {
          id: "sq-1",
          question: "Draft Q",
          answer: "Draft A",
          blocks: [],
          status: "done",
          error: null,
          createdAtMs: 1,
          providerLabel: "Claude",
        },
      ],
    },
  });

  state = applyOpenSidePanelTab(state, {
    id: "tab:side-question",
    kind: "side_question",
    title: "Side Question",
    hostId: "host-a",
    agentId: null,
    cwd: "~",
  });
  assert.equal(state.sidePanelOpen, true);

  // Promote draft -> optimistic agent opt_1
  state = promoteDraftSidePanelScope(state, "host-a", "opt_1", "/repo-new");
  assert.equal(state.sidePanelScopeKey, "host-a::opt_1");
  assert.equal(state.sidePanelOpen, true);
  assert.equal(state.sidePanelTabs[0].agentId, "opt_1");
  assert.equal(state.sidePanelTabs[0].cwd, "/repo-new");
  assert.equal(state.sidePanelByScope["draft::host-a"], undefined);
  assert.equal(state.sideQuestionsByScope["host-a::opt_1"]?.length, 1);

  // Remap optimistic opt_1 -> confirmed ag_real
  state = remapOptimisticSidePanelScopes(state, "host-a", { opt_1: "ag_real" });
  assert.equal(state.sidePanelScopeKey, "host-a::ag_real");
  assert.equal(state.sidePanelTabs[0].agentId, "ag_real");

  // Next new draft starts cleanly closed
  const nextDraft = switchSidePanelScope(state, "draft::host-a");
  assert.equal(nextDraft.sidePanelOpen, false);
  assert.equal(nextDraft.sidePanelTabs.length, 0);
});

it("enforces auto-open policy, userDismissed per-scope isolation, and unseen activity tracking", () => {
  let state = makeBaseState({ sidePanelOpen: false, sidePanelUserDismissed: false });

  // 1. Auto-open when closed & not dismissed -> opens and activates
  state = applyOpenSidePanelTab(
    state,
    { id: "tab:side-question", kind: "side_question", title: "Side Question", hostId: "host-a", agentId: "agent-a" },
    { source: "auto" },
  );
  assert.equal(state.sidePanelOpen, true);
  assert.equal(state.activeSidePanelTabId, "tab:side-question");
  assert.equal(state.sidePanelUnseenTabIds.length, 0);

  // 2. Auto-open while panel already open on another tab -> adds in background without stealing focus
  state = applyOpenSidePanelTab(
    state,
    { id: "tab:file:host-a::/repo-a::foo.ts", kind: "file", title: "foo.ts", filePath: "foo.ts", hostId: "host-a", agentId: "agent-a", cwd: "/repo-a" },
    { source: "auto", activate: true },
  );
  assert.equal(state.activeSidePanelTabId, "tab:side-question");
  assert.equal(state.sidePanelTabs.length, 2);

  // 3. Auto-open while panel is open on Launchpad (activeTabId === null) & activate=true -> activates
  state = { ...state, activeSidePanelTabId: null };
  state = applyOpenSidePanelTab(
    state,
    { id: "tab:terminal", kind: "terminal", title: "Terminal", hostId: "host-a", agentId: "agent-a", cwd: "/repo-a" },
    { source: "auto", activate: true, terminalFocused: true },
  );
  assert.equal(state.activeSidePanelTabId, "tab:terminal");
  assert.equal(state.terminalFocused, true);

  // 4. Explicit close sets userDismissed=true -> auto-open stays closed & records unseen activity
  state = { ...state, sidePanelOpen: false, sidePanelUserDismissed: true, terminalFocused: false };
  state = applyOpenSidePanelTab(
    state,
    { id: "tab:review", kind: "review", title: "Review", hostId: "host-a", agentId: "agent-a", cwd: "/repo-a" },
    { source: "auto" },
  );
  assert.equal(state.sidePanelOpen, false);
  assert.equal(state.sidePanelUserDismissed, true);
  assert.ok(state.sidePanelTabs.some((t) => t.id === "tab:review"));
  assert.deepEqual(state.sidePanelUnseenTabIds, ["tab:review"]);

  // 5. userDismissed is per-session: session B is NOT dismissed
  const stateB = switchSidePanelScope(state, "host-a::agent-b");
  assert.equal(stateB.sidePanelUserDismissed, false);
  assert.equal(stateB.sidePanelUnseenTabIds.length, 0);

  // 6. User-triggered open clears userDismissed and unseenTabIds
  const reopenedA = applyOpenSidePanelTab(
    state,
    { id: "tab:review", kind: "review", title: "Review", hostId: "host-a", agentId: "agent-a", cwd: "/repo-a" },
    { source: "user" },
  );
  assert.equal(reopenedA.sidePanelOpen, true);
  assert.equal(reopenedA.sidePanelUserDismissed, false);
  assert.equal(reopenedA.sidePanelUnseenTabIds.length, 0);
});

it("reopens closed tabs in LIFO order up to cap and normalizes invalid splits", () => {
  const tab1: SidePanelTab = { id: "tab:review", kind: "review", title: "Review", hostId: "host-a", agentId: "agent-a", cwd: "/repo-a" };
  const tab2: SidePanelTab = { id: "tab:files", kind: "files", title: "Files", hostId: "host-a", agentId: "agent-a", cwd: "/repo-a" };
  const closedStack: SidePanelTab[] = [tab2, tab1];

  let state = makeBaseState({
    sidePanelOpen: false,
    sidePanelTabs: [],
    activeSidePanelTabId: null,
    sidePanelClosedTabs: closedStack,
    sidePanelUserDismissed: true,
  });

  const first = applyReopenClosedSidePanelTab(state);
  assert.equal(first.reopenedTab?.id, "tab:files");
  assert.equal(first.state.sidePanelOpen, true);
  assert.equal(first.state.sidePanelUserDismissed, false);
  assert.equal(first.state.activeSidePanelTabId, "tab:files");
  assert.deepEqual(first.state.sidePanelClosedTabs.map((t) => t.id), ["tab:review"]);

  const second = applyReopenClosedSidePanelTab(first.state);
  assert.equal(second.reopenedTab?.id, "tab:review");
  assert.equal(second.state.activeSidePanelTabId, "tab:review");
  assert.equal(second.state.sidePanelClosedTabs.length, 0);

  // Split normalization checks
  assert.equal(normalizeSidePanelSplit([tab1], "tab:review", { secondaryTabId: "tab:files", ratio: 0.5 }), null);
  assert.equal(normalizeSidePanelSplit([tab1, tab2], "tab:review", { secondaryTabId: "tab:review", ratio: 0.5 }), null);
  assert.deepEqual(
    normalizeSidePanelSplit([tab1, tab2], "tab:review", { secondaryTabId: "tab:files", ratio: 0.95 }),
    { secondaryTabId: "tab:files", ratio: 0.75 },
  );
  assert.equal(SIDE_PANEL_MAX_CLOSED_TABS, 10);
});

it("clamps effective side panel width without mutating stored preference", () => {
  // Stored 700px on 1000px viewport with 260px left sidebar -> avail 740px -> max(320, min(700, 380)) = 380px (center = 360px)
  assert.equal(clampEffectiveSidePanelWidth(700, 1000, 260), 380);
  // Very narrow viewport -> floor at 320px
  assert.equal(clampEffectiveSidePanelWidth(700, 620, 0), 320);

  const panes = resolveWorkspacePaneWidths({
    viewportWidth: 1000,
    sidebarOpen: true,
    sidebarPrefWidth: 260,
    sidePanelOpen: true,
    sidePanelPrefWidth: 700,
  });
  assert.equal(panes.leftWidthPx, 260);
  assert.equal(panes.rightWidthPx, 380);
  assert.equal(panes.centerWidthPx, 360);
});

it("persists to orbit.desktop.sidePanel.v1, strips transient fields, enforces LRU cap, and survives corrupt JSON", () => {
  const storageMap = new Map<string, string>();
  const mockStorage: Pick<Storage, "getItem" | "setItem"> = {
    getItem: (k) => storageMap.get(k) ?? null,
    setItem: (k, v) => {
      storageMap.set(k, v);
    },
  };

  let state = makeBaseState();
  state = applyOpenSidePanelTab(state, {
    id: "tab:file:host-a::/repo-a::src/index.ts",
    kind: "file",
    title: "index.ts",
    filePath: "src/index.ts",
    hostId: "host-a",
    agentId: "agent-a",
    cwd: "/repo-a",
    focusLine: 42,
    focusEndLine: 50,
    focusNonce: 9,
  });

  savePersistedSidePanelSnapshots(state, mockStorage, 5000);
  const raw = storageMap.get(SIDE_PANEL_STORAGE_KEY);
  assert.ok(raw, "expected serialized payload in localStorage");
  const parsed = JSON.parse(raw);
  assert.equal(parsed.version, 1);
  assert.equal(parsed.byScope["host-a::agent-a"].tabs[0].focusNonce, undefined);
  assert.equal(parsed.byScope["host-a::agent-a"].tabs[0].focusLine, undefined);
  assert.equal(parsed.byScope["host-a::agent-a"].tabs[0].focusEndLine, undefined);

  const hydrated = loadPersistedSidePanelSnapshots(mockStorage);
  assert.equal(hydrated["host-a::agent-a"]?.open, true);
  assert.equal(hydrated["host-a::agent-a"]?.tabs[0]?.filePath, "src/index.ts");

  // LRU cap of 100
  const manyScopes: Record<string, (typeof hydrated)[string]> = {};
  for (let i = 0; i < SIDE_PANEL_MAX_SCOPES + 15; i += 1) {
    manyScopes[`host-a::ag-${i}`] = {
      open: true,
      tabs: [{ id: "tab:review", kind: "review", title: "Review", hostId: "host-a", agentId: `ag-${i}`, cwd: "/repo" }],
      activeTabId: "tab:review",
      split: null,
      userDismissed: false,
      closedTabs: [],
      unseenTabIds: [],
      lastUsedAt: i + 1,
    };
  }
  const serializedMany = serializeSidePanelPersistence(
    makeBaseState({ sidePanelScopeKey: null, sidePanelByScope: manyScopes }),
    99999,
  );
  assert.equal(Object.keys(serializedMany.byScope).length, SIDE_PANEL_MAX_SCOPES);
  assert.equal(serializedMany.byScope["host-a::ag-0"], undefined);
  assert.ok(serializedMany.byScope[`host-a::ag-${SIDE_PANEL_MAX_SCOPES + 14}`]);

  // Corrupt JSON & wrong version safely return {}
  mockStorage.setItem(SIDE_PANEL_STORAGE_KEY, "{not valid json");
  assert.deepEqual(loadPersistedSidePanelSnapshots(mockStorage), {});
  mockStorage.setItem(SIDE_PANEL_STORAGE_KEY, JSON.stringify({ version: 99, byScope: {} }));
  assert.deepEqual(loadPersistedSidePanelSnapshots(mockStorage), {});
});

it("integrates live store actions: selectAgent, startNewThreadDraft, selectHost, archiveThread, deleteThreadPermanently, archiveSubagent, compact collapse, and dirty draft preservation", async (t) => {
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");

  t.mock.method(orbitIpc, "openAgentTimeline", async () => {});
  t.mock.method(orbitIpc, "markAgentRead", async () => {});
  t.mock.method(orbitIpc, "markAgentSeen", async () => {});
  t.mock.method(orbitIpc, "listProviderSubagents", async () => {});
  t.mock.method(orbitIpc, "archiveAgent", async () => {});
  t.mock.method(orbitIpc, "deleteAgent", async () => {});
  t.mock.method(orbitIpc, "refreshQuotas", async () => {});
  t.mock.method(orbitActions, "refreshSidebarView", () => {});
  t.mock.method(orbitActions, "pullStageDelta", async () => {});
  t.mock.method(orbitActions, "refreshGit", async () => {});
  t.mock.method(orbitActions, "inspectGitRepos", async () => null);
  t.mock.method(orbitActions, "ensureWorkspaceFiles", async () => {});
  t.mock.method(orbitActions, "loadWorkspaceFile", async () => {});

  const detailA = makeHostDetail("host-a", [
    { agent_id: "ag-1", cwd: "/repo-1", workspace_id: "ws-1" },
    { agent_id: "ag-2", cwd: "/repo-2", workspace_id: "ws-2" },
    { agent_id: "child-1", cwd: "/repo-1", parent_agent_id: "ag-1", parent_host_id: "host-a" },
  ]);
  const detailB = makeHostDetail("host-b", [
    { agent_id: "ag-b1", cwd: "/repo-b1", workspace_id: "ws-b1" },
  ]);

  Object.assign(getOrbitState(), {
    fleet: {
      revision: 1,
      total_pending_approvals: 0,
      hosts: [detailA.host, detailB.host],
      projects: [],
    },
    hostDetails: { "host-a": detailA, "host-b": detailB },
    selectedHostId: "host-a",
    selectedAgentId: "ag-1",
    selectedWorkspaceCwd: "/repo-1",
    isDraftNewSession: false,
    isCompactViewport: false,
    isTightForDualSidebars: true,
    sidebarOpen: true,
    sidebarDesktopOpenPref: true,
    sidebarAutoYieldedForSidePanel: false,
    sidePanelOpen: false,
    sidePanelTabs: [],
    activeSidePanelTabId: null,
    sidePanelSplit: null,
    sidePanelByScope: {},
    sidePanelScopeKey: "host-a::ag-1",
    sidePanelUserDismissed: false,
    sidePanelClosedTabs: [],
    sidePanelUnseenTabIds: [],
    sidePanelCollapsedByResize: false,
    archivedThreads: {},
    archivedSubagents: {},
    fileEditorDrafts: {},
    pendingUnsavedFileAction: null,
  });

  // Open review + dirty file tab + subagent tab on ag-1; sidebar auto-yields because tight
  orbitActions.openReviewTab();
  orbitActions.openFileInSidePanel("src/dirty.ts");
  const dirtyKey = "host-a::/repo-1::src/dirty.ts";
  Object.assign(getOrbitState().fileEditorDrafts, {
    [dirtyKey]: {
      hostId: "host-a",
      cwd: "/repo-1",
      path: "src/dirty.ts",
      mode: "edit",
      content: "edited",
      baseContent: "orig",
      dirty: true,
      saving: false,
      saveError: null,
      conflict: false,
      lineEnding: "lf",
    },
  });
  orbitActions.openSubagentTab({
    callId: "child-1",
    role: "Worker",
    promptPreview: "Work",
    childHostId: "host-a",
    childAgentId: "child-1",
    parentHostId: "host-a",
    parentAgentId: "ag-1",
  });
  assert.equal(getOrbitState().sidePanelOpen, true);
  assert.equal(getOrbitState().sidebarAutoYieldedForSidePanel, true);
  assert.equal(getOrbitState().sidebarOpen, false);

  // Attempting to close dirty file tab triggers pendingUnsavedFileAction and does NOT push to closedTabs
  orbitActions.closeSidePanelTab("tab:file:host-a::/repo-1::src/dirty.ts");
  assert.ok(getOrbitState().pendingUnsavedFileAction);
  assert.equal(getOrbitState().sidePanelClosedTabs.length, 0);

  // Switching to ag-2 hides tabs, restores auto-yielded left sidebar, clears pendingUnsavedFileAction, preserves dirty draft!
  orbitActions.selectAgent("host-a", "ag-2");
  assert.equal(getOrbitState().sidePanelScopeKey, "host-a::ag-2");
  assert.equal(getOrbitState().sidePanelOpen, false);
  assert.equal(getOrbitState().sidePanelTabs.length, 0);
  assert.equal(getOrbitState().sidebarOpen, true);
  assert.equal(getOrbitState().sidebarAutoYieldedForSidePanel, false);
  assert.equal(getOrbitState().pendingUnsavedFileAction, null);
  assert.equal(getOrbitState().fileEditorDrafts[dirtyKey]?.dirty, true);

  // Archiving subagent on cached parent ag-1 removes its tab from ag-1's snapshot
  orbitActions.archiveSubagent("host-a", "ag-1", { id: "child-1", childAgentId: "child-1" });
  const cachedAg1 = getOrbitState().sidePanelByScope["host-a::ag-1"];
  assert.ok(cachedAg1);
  assert.ok(!cachedAg1.tabs.some((tab: SidePanelTab) => tab.kind === "subagent"));

  // Switch back to ag-1 -> panel reopens & sidebar re-yields
  orbitActions.selectAgent("host-a", "ag-1");
  assert.equal(getOrbitState().sidePanelOpen, true);
  assert.equal(getOrbitState().sidebarOpen, false);
  assert.equal(getOrbitState().sidebarAutoYieldedForSidePanel, true);

  // Compact resize collapses with collapsedByResize (NOT userDismissed) and restores on widen
  orbitActions.updateViewportWidth(640);
  assert.equal(getOrbitState().isCompactViewport, true);
  assert.equal(getOrbitState().sidePanelOpen, false);
  assert.equal(getOrbitState().sidePanelCollapsedByResize, true);
  assert.equal(getOrbitState().sidePanelUserDismissed, false);

  orbitActions.updateViewportWidth(1440);
  assert.equal(getOrbitState().isCompactViewport, false);
  assert.equal(getOrbitState().sidePanelOpen, true);
  assert.equal(getOrbitState().sidePanelCollapsedByResize, false);

  // Close review tab -> reopen with reopenClosedSidePanelTab
  orbitActions.closeSidePanelTab("tab:review");
  assert.ok(!getOrbitState().sidePanelTabs.some((tab: SidePanelTab) => tab.id === "tab:review"));
  orbitActions.reopenClosedSidePanelTab();
  assert.equal(getOrbitState().activeSidePanelTabId, "tab:review");

  // startNewThreadDraft -> starts closed cleanly
  orbitActions.startNewThreadDraft("host-a", "/repo-1");
  assert.equal(getOrbitState().sidePanelScopeKey, "draft::host-a");
  assert.equal(getOrbitState().sidePanelOpen, false);
  assert.equal(getOrbitState().sidePanelTabs.length, 0);

  // selectHost switches scope cleanly
  orbitActions.selectHost("host-b");
  assert.equal(getOrbitState().sidePanelScopeKey, "host-b::ag-b1");
  assert.equal(getOrbitState().sidePanelOpen, false);

  // archiveThread drops archived session snapshot (with fallback to ag-2)
  orbitActions.selectAgent("host-a", "ag-1");
  assert.equal(getOrbitState().sidePanelOpen, true);
  orbitActions.archiveThread("host-a", "ag-1");
  assert.equal(getOrbitState().sidePanelByScope["host-a::ag-1"], undefined);
  assert.equal(getOrbitState().selectedAgentId, "ag-2");

  // deleteThreadPermanently on ag-2 drops snapshot and falls back to closed draft
  orbitActions.openReviewTab();
  assert.equal(getOrbitState().sidePanelOpen, true);
  await orbitActions.deleteThreadPermanently("host-a", "ag-2");
  assert.equal(getOrbitState().sidePanelByScope["host-a::ag-2"], undefined);
  assert.equal(getOrbitState().isDraftNewSession, true);
  assert.equal(getOrbitState().sidePanelOpen, false);
  assert.equal(getOrbitState().sidePanelTabs.length, 0);
});

it("renders ArtifactsTab and SideQuestionTab from tab scope rather than current selection", async () => {
  const { ArtifactsTab } = await server.ssrLoadModule("/src/components/artifacts/artifacts-tab.tsx");
  const { SideQuestionTab } = await server.ssrLoadModule(
    "/src/components/side-panel/side-question-tab.tsx",
  );
  const { getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");

  const entryA: SideQuestionEntry = {
    id: "sq-a",
    question: "Question belonging strictly to host-a::agent-a",
    answer: "Answer for agent-a",
    blocks: [],
    status: "done",
    error: null,
    createdAtMs: 1,
    providerLabel: "Claude",
  };
  const entryB: SideQuestionEntry = {
    id: "sq-b",
    question: "Wrong session host-b::agent-b question",
    answer: "Wrong answer",
    blocks: [],
    status: "done",
    error: null,
    createdAtMs: 2,
    providerLabel: "Codex",
  };

  const detailA = makeHostDetail("host-a", [
    { agent_id: "agent-a", cwd: "/repo-a", workspace_id: "ws-a", provider_label: "Claude A" },
  ]);
  detailA.artifacts = [
    {
      artifact_id: "art-a",
      workspace_id: "ws-a",
      title: "Artifact From Host A",
      kind: "markdown",
      version: 1,
      updated_at: "2026-01-01T00:00:00Z",
    },
  ] as never;

  const detailB = makeHostDetail("host-b", [
    { agent_id: "agent-b", cwd: "/repo-b", workspace_id: "ws-b", provider_label: "Codex B" },
  ]);
  detailB.artifacts = [
    {
      artifact_id: "art-b",
      workspace_id: "ws-b",
      title: "Wrong Artifact From Host B",
      kind: "markdown",
      version: 1,
      updated_at: "2026-01-01T00:00:00Z",
    },
  ] as never;

  // Intentionally point current selection at host-b::agent-b while rendering tabs bound to host-a::agent-a!
  Object.assign(getOrbitState(), {
    selectedHostId: "host-b",
    selectedAgentId: "agent-b",
    selectedWorkspaceCwd: "/repo-b",
    isDraftNewSession: false,
    hostDetails: { "host-a": detailA, "host-b": detailB },
    sideQuestionsByScope: {
      "host-a::agent-a": [entryA],
      "host-b::agent-b": [entryB],
    },
    sideQuestionDrafts: {
      "host-a::agent-a": "draft-for-a",
      "host-b::agent-b": "draft-for-b",
    },
  });

  const artifactsTab: SidePanelTab = {
    id: "tab:artifacts",
    kind: "artifacts",
    title: "Artifacts",
    hostId: "host-a",
    agentId: "agent-a",
    workspaceId: "ws-a",
    cwd: "/repo-a",
    artifactId: "art-a",
  };
  const artifactsHtml = renderToStaticMarkup(createElement(ArtifactsTab, { tab: artifactsTab }));
  assert.match(artifactsHtml, /Artifact From Host A/);
  assert.doesNotMatch(artifactsHtml, /Wrong Artifact From Host B/);

  const sideQuestionTab: SidePanelTab = {
    id: "tab:side-question",
    kind: "side_question",
    title: "Side Question",
    hostId: "host-a",
    agentId: "agent-a",
    cwd: "/repo-a",
  };
  const sqHtml = renderToStaticMarkup(createElement(SideQuestionTab, { tab: sideQuestionTab }));
  assert.match(sqHtml, /Question belonging strictly to host-a::agent-a/);
  assert.doesNotMatch(sqHtml, /Wrong session host-b::agent-b question/);
  assert.match(sqHtml, /Claude A/);
});

it("keeps sidePanelTabScopeKey consistent for agent and draft tabs", () => {
  assert.equal(
    sidePanelTabScopeKey({ hostId: "h1", agentId: "ag1" }),
    "h1::ag1",
  );
  assert.equal(
    sidePanelTabScopeKey({ hostId: "h1", agentId: null }),
    "draft::h1",
  );
  assert.equal(
    sidePanelTabScopeKey({ hostId: "remote", parentHostId: "local", parentAgentId: "root" }),
    "local::root",
  );
});

it("prunes archived subagent tabs cleanly across live and cached parent snapshots", () => {
  const state = makeBaseState({
    sidePanelOpen: true,
    sidePanelTabs: [
      {
        id: "tab:subagent:agent:host-a:child-a1",
        kind: "subagent",
        title: "Worker",
        hostId: "host-a",
        parentHostId: "host-a",
        parentAgentId: "agent-a",
        childAgentId: "child-a1",
      },
    ],
    activeSidePanelTabId: "tab:subagent:agent:host-a:child-a1",
    sidebarAutoYieldedForSidePanel: true,
    sidebarDesktopOpenPref: true,
    sidebarOpen: false,
  });

  const next = removeSubagentTabsFromScopes(state, "host-a", "agent-a", [
    { id: "child-a1", childAgentId: "child-a1" },
  ]);
  assert.equal(next.sidePanelTabs.length, 0);
  assert.equal(next.sidePanelOpen, false);
  assert.equal(next.sidebarOpen, true);
  assert.equal(next.sidebarAutoYieldedForSidePanel, false);
});

it("rebinds draft workspace tabs to the newly picked project while leaving session and file tabs pinned", () => {
  const state = makeBaseState({
    selectedHostId: "host-a",
    selectedAgentId: null,
    isDraftNewSession: true,
    selectedWorkspaceCwd: "/repo-old",
    sidePanelScopeKey: "draft::host-a",
    sidePanelOpen: true,
    sidePanelTabs: [
      { id: "tab:files", kind: "files", title: "Files", hostId: "host-a", agentId: null, cwd: "/repo-old" },
      { id: "tab:file:x", kind: "file", title: "x.ts", hostId: "host-a", agentId: null, cwd: "/repo-old", filePath: "x.ts" },
    ],
    sidePanelClosedTabs: [
      { id: "tab:review", kind: "review", title: "Review", hostId: "host-a", agentId: null, cwd: "/repo-old" },
    ],
    activeSidePanelTabId: "tab:files",
  });

  const next = rebindDraftSidePanelCwd(state, "/repo-new");
  assert.equal(next.sidePanelTabs.find((t) => t.id === "tab:files")?.cwd, "/repo-new");
  assert.equal(next.sidePanelTabs.find((t) => t.id === "tab:file:x")?.cwd, "/repo-old");
  assert.equal(next.sidePanelClosedTabs[0]?.cwd, "/repo-new");
  assert.equal(rebindDraftSidePanelCwd(next, "/repo-new"), next);
  assert.equal(rebindDraftSidePanelCwd({ ...state, isDraftNewSession: false }, "/repo-new").sidePanelTabs, state.sidePanelTabs);
});

it("activates destination file tab on gotoLspDefinition and ignores stale results after scope switch (P0 #1)", async () => {
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");

  const origGoto = orbitIpc.lspGotoDefinition;
  const origReadFile = orbitIpc.readWorkspaceFile;
  const origOpenTimeline = orbitIpc.openAgentTimeline;
  const origListSub = orbitIpc.listProviderSubagents;
  const origMarkSeen = orbitIpc.markAgentSeen;
  const origFetchGitStatus = orbitIpc.fetchGitStatus;
  const origFetchGitDiff = orbitIpc.fetchGitDiff;
  const origInspectGit = orbitIpc.inspectGitRepos;
  const origGetSidebar = orbitIpc.getSidebarView;

  try {
    orbitIpc.readWorkspaceFile = async () => ({
      path: "src/b.ts",
      content: "export const b = 1;\n",
      truncated: false,
      size_bytes: 20,
      is_binary: false,
      language: "typescript",
    });
    orbitIpc.openAgentTimeline = async () => undefined;
    orbitIpc.listProviderSubagents = async () => [];
    orbitIpc.markAgentSeen = async () => undefined;
    orbitIpc.fetchGitStatus = async () => undefined;
    orbitIpc.fetchGitDiff = async () => undefined;
    orbitIpc.inspectGitRepos = async () => null;
    orbitIpc.getSidebarView = async () => ({ projects: [], archived_count: 0 });

    const detailA = makeHostDetail("host-a", [
      { agent_id: "ag-1", cwd: "/repo-1" },
      { agent_id: "ag-2", cwd: "/repo-2" },
    ]);
    Object.assign(getOrbitState(), {
      ...makeBaseState(),
      hostDetails: { "host-a": detailA as never },
      selectedHostId: "host-a",
      selectedAgentId: "ag-1",
      selectedWorkspaceCwd: "/repo-1",
      isDraftNewSession: false,
      sidePanelScopeKey: "host-a::ag-1",
    });

    orbitActions.openFileInSidePanel("src/a.ts", { hostId: "host-a", cwd: "/repo-1" });
    const fileATabId = getOrbitState().activeSidePanelTabId;
    assert.ok(fileATabId && fileATabId.includes("src/a.ts"));

    orbitIpc.lspGotoDefinition = async () => [
      { path: "src/b.ts", line: 12, col: 4, end_line: 12, end_col: 10 },
    ];
    const loc = await orbitActions.gotoLspDefinition("host-a", "/repo-1", "src/a.ts", 3, 5);
    assert.ok(loc);
    assert.ok(
      getOrbitState().activeSidePanelTabId?.includes("src/b.ts"),
      "gotoLspDefinition should focus destination file tab when panel is already open",
    );

    // Mid-flight scope switch: stale LSP response must not pollute ag-2's side panel
    let resolveDeferred!: (v: unknown) => void;
    orbitIpc.lspGotoDefinition = () =>
      new Promise((resolve) => {
        resolveDeferred = resolve;
      });
    const pending = orbitActions.gotoLspDefinition("host-a", "/repo-1", "src/b.ts", 1, 1);
    orbitActions.selectAgent("host-a", "ag-2");
    orbitActions.openReviewTab();
    resolveDeferred([{ path: "src/c.ts", line: 1, col: 1, end_line: 1, end_col: 2 }]);
    const staleResult = await pending;
    assert.equal(staleResult, null);
    assert.equal(
      getOrbitState().sidePanelTabs.some((t: SidePanelTab) => t.filePath === "src/c.ts"),
      false,
    );
  } finally {
    orbitIpc.lspGotoDefinition = origGoto;
    orbitIpc.readWorkspaceFile = origReadFile;
    orbitIpc.openAgentTimeline = origOpenTimeline;
    orbitIpc.listProviderSubagents = origListSub;
    orbitIpc.markAgentSeen = origMarkSeen;
    orbitIpc.fetchGitStatus = origFetchGitStatus;
    orbitIpc.fetchGitDiff = origFetchGitDiff;
    orbitIpc.inspectGitRepos = origInspectGit;
    orbitIpc.getSidebarView = origGetSidebar;
  }
});

it("preserves cross-host peer tabs opened from Personal Agent across switches, persistence, and reopen (P0 #2)", async () => {
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");

  const origOpenTimeline = orbitIpc.openAgentTimeline;
  const origListSub = orbitIpc.listProviderSubagents;
  const origMarkSeen = orbitIpc.markAgentSeen;
  const origFetchGitStatus = orbitIpc.fetchGitStatus;
  const origFetchGitDiff = orbitIpc.fetchGitDiff;
  const origInspectGit = orbitIpc.inspectGitRepos;
  const origGetSidebar = orbitIpc.getSidebarView;
  const origGetStage = orbitIpc.getAgentStageWindow;

  try {
    orbitIpc.openAgentTimeline = async () => undefined;
    orbitIpc.listProviderSubagents = async () => [];
    orbitIpc.markAgentSeen = async () => undefined;
    orbitIpc.fetchGitStatus = async () => undefined;
    orbitIpc.fetchGitDiff = async () => undefined;
    orbitIpc.inspectGitRepos = async () => null;
    orbitIpc.getSidebarView = async () => ({ projects: [], archived_count: 0 });
    orbitIpc.getAgentStageWindow = async () => null;

    const detailA = makeHostDetail("host-a", [
      { agent_id: "ag-personal", cwd: "/home/personal" },
      { agent_id: "ag-other", cwd: "/repo-other" },
    ]);
    const detailB = makeHostDetail("host-b", [
      { agent_id: "ag-worker", cwd: "/remote/repo", title: "Remote Worker" },
    ]);

    Object.assign(getOrbitState(), {
      ...makeBaseState(),
      hostDetails: { "host-a": detailA, "host-b": detailB },
      selectedHostId: "host-a",
      selectedAgentId: "ag-personal",
      selectedWorkspaceCwd: "/home/personal",
      isDraftNewSession: false,
      sidePanelScopeKey: "host-a::ag-personal",
    });

    orbitActions.openPeerSplitTab("host-b", "ag-worker", "Remote Worker");
    const opened = getOrbitState().sidePanelTabs.find(
      (t: SidePanelTab) => t.id === "tab:peer:host-b::ag-worker",
    );
    assert.ok(opened);
    assert.equal(opened.hostId, "host-b");
    assert.equal(opened.parentHostId, "host-a");

    // Switch away to ag-other and back to ag-personal -> cross-host peer tab survives
    orbitActions.selectAgent("host-a", "ag-other");
    assert.equal(getOrbitState().sidePanelTabs.length, 0);
    orbitActions.selectAgent("host-a", "ag-personal");
    assert.equal(
      getOrbitState().sidePanelTabs.some((t: SidePanelTab) => t.id === "tab:peer:host-b::ag-worker"),
      true,
    );

    // Persistence round-trip preserves parentHostId and keeps tab valid on reload
    const storage = new Map<string, string>();
    const mockStorage = {
      getItem: (k: string) => storage.get(k) ?? null,
      setItem: (k: string, v: string) => {
        storage.set(k, v);
      },
    };
    savePersistedSidePanelSnapshots(getOrbitState(), mockStorage, 10_000);
    const restored = loadPersistedSidePanelSnapshots(mockStorage);
    const restoredTab = restored["host-a::ag-personal"]?.tabs.find(
      (t) => t.id === "tab:peer:host-b::ag-worker",
    );
    assert.equal(restoredTab?.parentHostId, "host-a");

    // Close and reopen via ⌘⇧T
    orbitActions.closeSidePanelTab("tab:peer:host-b::ag-worker");
    assert.equal(getOrbitState().sidePanelTabs.length, 0);
    orbitActions.reopenClosedSidePanelTab();
    assert.equal(getOrbitState().activeSidePanelTabId, "tab:peer:host-b::ag-worker");
  } finally {
    orbitIpc.openAgentTimeline = origOpenTimeline;
    orbitIpc.listProviderSubagents = origListSub;
    orbitIpc.markAgentSeen = origMarkSeen;
    orbitIpc.fetchGitStatus = origFetchGitStatus;
    orbitIpc.fetchGitDiff = origFetchGitDiff;
    orbitIpc.inspectGitRepos = origInspectGit;
    orbitIpc.getSidebarView = origGetSidebar;
    orbitIpc.getAgentStageWindow = origGetStage;
  }
});

it("renders BrowserTab from tab scope and targets ReviewTab actions to tab cwd (P1 #1)", async () => {
  const { BrowserTab } = await server.ssrLoadModule("/src/components/side-panel/browser-tab.tsx");
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");

  const origFetchGitStatus = orbitIpc.fetchGitStatus;
  const origFetchGitDiff = orbitIpc.fetchGitDiff;
  const origGetGitReview = orbitIpc.getGitReviewSnapshot;

  try {
    const fetchedGitTargets: Array<{ hostId: string; cwd: string; staged: boolean; path: string | null }> = [];
    orbitIpc.fetchGitStatus = async () => undefined;
    orbitIpc.fetchGitDiff = async (hostId: string, cwd: string, path: string | null, staged: boolean) => {
      fetchedGitTargets.push({ hostId, cwd, path, staged });
    };
    orbitIpc.getGitReviewSnapshot = async () => null;

    const detailA = makeHostDetail("host-a", [{ agent_id: "agent-a", cwd: "/repo-a" }]);
    const detailB = makeHostDetail("host-b", [{ agent_id: "agent-b", cwd: "/repo-b" }]);

    Object.assign(getOrbitState(), {
      ...makeBaseState(),
      selectedHostId: "host-b",
      selectedAgentId: "agent-b",
      selectedWorkspaceCwd: "/repo-b",
      isDraftNewSession: false,
      hostDetails: { "host-a": detailA, "host-b": detailB },
      stages: {
        "host-a::agent-a": {
          insights: { detected_local_urls: ["http://localhost:4173"] },
        },
        "host-b::agent-b": {
          insights: { detected_local_urls: ["http://localhost:9999"] },
        },
      },
      sidePanelTabs: [
        {
          id: "tab:review",
          kind: "review",
          title: "Review",
          hostId: "host-a",
          agentId: "agent-a",
          cwd: "/repo-a",
        },
      ],
      selectedDiffPath: "src/old.ts",
    });

    const browserTab: SidePanelTab = {
      id: "tab:browser",
      kind: "browser",
      title: "Browser",
      hostId: "host-a",
      agentId: "agent-a",
      cwd: "/repo-a",
      url: "",
    };
    const browserHtml = renderToStaticMarkup(createElement(BrowserTab, { tab: browserTab, visible: true }));
    assert.match(browserHtml, /localhost:4173/);
    assert.doesNotMatch(browserHtml, /localhost:9999/);

    orbitActions.setReviewScope("working_tree");
    orbitActions.setDiffStaged(true);
    orbitActions.selectDiffFile("src/a.ts");
    await new Promise((r) => setTimeout(r, 0));
    assert.equal(fetchedGitTargets.length, 3);
    assert.deepEqual(
      fetchedGitTargets.map((x) => `${x.hostId}::${x.cwd}`),
      ["host-a::/repo-a", "host-a::/repo-a", "host-a::/repo-a"],
    );

    // startNewThreadDraft & markThreadUnread clear selectedDiffPath
    Object.assign(getOrbitState(), { selectedDiffPath: "src/a.ts" });
    orbitActions.startNewThreadDraft("host-a", "/repo-a");
    assert.equal(getOrbitState().selectedDiffPath, null);
  } finally {
    orbitIpc.fetchGitStatus = origFetchGitStatus;
    orbitIpc.fetchGitDiff = origFetchGitDiff;
    orbitIpc.getGitReviewSnapshot = origGetGitReview;
  }
});

it("skips child subagents on parent archive fallback and prunes remotely archived scopes without drafts (P1 #2)", async () => {
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { collectRemotelyArchivedAgentScopes } = await server.ssrLoadModule(
    "/src/state/store-helpers.ts",
  );
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");

  const origArchive = orbitIpc.archiveAgent;
  const origGetSidebar = orbitIpc.getSidebarView;
  const origOpenTimeline = orbitIpc.openAgentTimeline;
  const origListSub = orbitIpc.listProviderSubagents;
  const origMarkSeen = orbitIpc.markAgentSeen;
  const origFetchGitStatus = orbitIpc.fetchGitStatus;
  const origFetchGitDiff = orbitIpc.fetchGitDiff;
  const origInspectGit = orbitIpc.inspectGitRepos;
  const origGetStage = orbitIpc.getAgentStageWindow;
  const origGetHostDetail = orbitIpc.getHostDetail;

  try {
    orbitIpc.archiveAgent = async () => undefined;
    orbitIpc.getSidebarView = async () => ({ projects: [], archived_count: 0 });
    orbitIpc.openAgentTimeline = async () => undefined;
    orbitIpc.listProviderSubagents = async () => [];
    orbitIpc.markAgentSeen = async () => undefined;
    orbitIpc.fetchGitStatus = async () => undefined;
    orbitIpc.fetchGitDiff = async () => undefined;
    orbitIpc.inspectGitRepos = async () => null;
    orbitIpc.getAgentStageWindow = async () => null;

    const detail = makeHostDetail("host-a", [
      { agent_id: "parent-1", cwd: "/repo-1" },
      { agent_id: "child-1", cwd: "/repo-1", parent_agent_id: "parent-1", parent_host_id: "host-a" },
      { agent_id: "sibling-2", cwd: "/repo-2" },
    ]);

    Object.assign(getOrbitState(), {
      ...makeBaseState(),
      hostDetails: { "host-a": detail },
      selectedHostId: "host-a",
      selectedAgentId: "parent-1",
      selectedWorkspaceCwd: "/repo-1",
      isDraftNewSession: false,
      sidePanelScopeKey: "host-a::parent-1",
      sidePanelOpen: true,
      sidePanelTabs: [
        { id: "tab:files", kind: "files", title: "Files", hostId: "host-a", agentId: "parent-1", cwd: "/repo-1" },
      ],
      activeSidePanelTabId: "tab:files",
      sidePanelByScope: {
        "host-a::sibling-2": {
          open: true,
          tabs: [
            {
              id: "tab:peer:host-a::child-1",
              kind: "peer",
              title: "Child",
              hostId: "host-a",
              parentHostId: "host-a",
              peerAgentId: "child-1",
            },
          ],
          activeTabId: "tab:peer:host-a::child-1",
          split: null,
          userDismissed: false,
          closedTabs: [],
          unseenTabIds: [],
          lastUsedAt: 100,
        },
      },
    });

    orbitActions.archiveThread("host-a", "parent-1");
    assert.equal(getOrbitState().selectedAgentId, "sibling-2");
    assert.equal(getOrbitState().sidePanelByScope["host-a::parent-1"], undefined);
    // Cascaded child cleanup should prune peer tabs referencing child-1 in sibling-2
    assert.equal(getOrbitState().sidePanelTabs.length, 0);

    // Remotely archived agent with NO composer draft is collected & pruned on reloadHostDetail
    const remoteArchivedDetail = makeHostDetail("host-a", [
      { agent_id: "sibling-2", cwd: "/repo-2" },
      { agent_id: "ag-remote-dead", cwd: "/repo-dead", archived_at_rfc3339: "2026-01-01T00:00:00Z" },
    ]);
    const collected = collectRemotelyArchivedAgentScopes(
      [["host-a", remoteArchivedDetail]],
      "host-a::sibling-2",
    );
    assert.equal(collected.keys.has("host-a::ag-remote-dead"), true);

    Object.assign(getOrbitState(), {
      composerDrafts: {},
      sidePanelByScope: {
        ...getOrbitState().sidePanelByScope,
        "host-a::ag-remote-dead": {
          open: true,
          tabs: [
            { id: "tab:files", kind: "files", title: "Files", hostId: "host-a", agentId: "ag-remote-dead", cwd: "/repo-dead" },
          ],
          activeTabId: "tab:files",
          split: null,
          userDismissed: false,
          closedTabs: [],
          unseenTabIds: [],
          lastUsedAt: 200,
        },
      },
    });
    orbitIpc.getHostDetail = async () => remoteArchivedDetail;
    await orbitActions.reloadHostDetail("host-a", false);
    assert.equal(getOrbitState().sidePanelByScope["host-a::ag-remote-dead"], undefined);
  } finally {
    orbitIpc.archiveAgent = origArchive;
    orbitIpc.getSidebarView = origGetSidebar;
    orbitIpc.openAgentTimeline = origOpenTimeline;
    orbitIpc.listProviderSubagents = origListSub;
    orbitIpc.markAgentSeen = origMarkSeen;
    orbitIpc.fetchGitStatus = origFetchGitStatus;
    orbitIpc.fetchGitDiff = origFetchGitDiff;
    orbitIpc.inspectGitRepos = origInspectGit;
    orbitIpc.getAgentStageWindow = origGetStage;
    orbitIpc.getHostDetail = origGetHostDetail;
  }
});

it("rebinds draft workspace tabs on startNewThreadDraft and Worktree draft promotion (P1 #3)", async () => {
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");

  const origGetSidebar = orbitIpc.getSidebarView;
  const origInspectGit = orbitIpc.inspectGitRepos;
  try {
    orbitIpc.getSidebarView = async () => ({ projects: [], archived_count: 0 });
    orbitIpc.inspectGitRepos = async () => null;

    const detail = makeHostDetail("host-a", []);
    Object.assign(getOrbitState(), {
      ...makeBaseState(),
      hostDetails: { "host-a": detail },
      selectedHostId: "host-a",
      selectedAgentId: null,
      selectedWorkspaceCwd: "/repo-1",
      isDraftNewSession: true,
      sidePanelScopeKey: "draft::host-a",
      sidePanelOpen: true,
      sidePanelTabs: [
        { id: "tab:files", kind: "files", title: "Files", hostId: "host-a", agentId: null, cwd: "/repo-1" },
        { id: "tab:browser", kind: "browser", title: "Browser", hostId: "host-a", agentId: null, cwd: "/repo-1", url: "" },
        { id: "tab:file:a", kind: "file", title: "a.ts", hostId: "host-a", agentId: null, cwd: "/repo-1", filePath: "a.ts" },
      ],
      activeSidePanelTabId: "tab:files",
    });

    orbitActions.startNewThreadDraft("host-a", "/repo-2");
    assert.equal(
      getOrbitState().sidePanelTabs.find((t: SidePanelTab) => t.id === "tab:files")?.cwd,
      "/repo-2",
    );
    assert.equal(
      getOrbitState().sidePanelTabs.find((t: SidePanelTab) => t.id === "tab:browser")?.cwd,
      "/repo-2",
    );
    assert.equal(
      getOrbitState().sidePanelTabs.find((t: SidePanelTab) => t.id === "tab:file:a")?.cwd,
      "/repo-1",
    );

    // Worktree promotion rebinds draft workspace tabs to the new worktree cwd while keeping file tabs pinned
    const promoted = promoteDraftSidePanelScope(getOrbitState(), "host-a", "ag-wt-1", "/repo-2/.worktrees/feat");
    assert.equal(
      promoted.sidePanelTabs.find((t) => t.id === "tab:files")?.cwd,
      "/repo-2/.worktrees/feat",
    );
    assert.equal(
      promoted.sidePanelTabs.find((t) => t.id === "tab:browser")?.cwd,
      "/repo-2/.worktrees/feat",
    );
    assert.equal(
      promoted.sidePanelTabs.find((t) => t.id === "tab:file:a")?.cwd,
      "/repo-1",
    );
  } finally {
    orbitIpc.getSidebarView = origGetSidebar;
    orbitIpc.inspectGitRepos = origInspectGit;
  }
});

it("treats attachExistingTerminal as user-initiated and skips archived/deleted targets on ⌘⇧T (P1 #4)", async () => {
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");

  const origEnsureSlot = orbitIpc.ensureTerminalSlot;
  const origAttachTerm = orbitIpc.attachTerminal;
  try {
    orbitIpc.ensureTerminalSlot = async () => 1;
    orbitIpc.attachTerminal = async () => undefined;

    Object.assign(getOrbitState(), {
      ...makeBaseState(),
      selectedHostId: "host-a",
      selectedAgentId: "ag-1",
      selectedWorkspaceCwd: "/repo-1",
      isDraftNewSession: false,
      sidePanelScopeKey: "host-a::ag-1",
      sidePanelOpen: false,
      sidePanelUserDismissed: true,
      terminalTabs: [],
    });

    await orbitActions.attachExistingTerminal("host-a", "term-1", "/repo-1", "shell");
    assert.equal(getOrbitState().sidePanelOpen, true);
    assert.equal(getOrbitState().sidePanelUserDismissed, false);
    assert.equal(getOrbitState().activeSidePanelTabId, "tab:terminal");
  } finally {
    orbitIpc.ensureTerminalSlot = origEnsureSlot;
    orbitIpc.attachTerminal = origAttachTerm;
  }

  // applyReopenClosedSidePanelTab skips archived peer, archived subagent, and archived board
  const detailA = makeHostDetail("host-a", [
    { agent_id: "ag-1", cwd: "/repo-1" },
    { agent_id: "peer-dead", cwd: "/repo-1", archived_at_rfc3339: "2026-01-01T00:00:00Z" },
    { agent_id: "child-alive", cwd: "/repo-1", parent_agent_id: "ag-1" },
  ]);
  detailA.workspaces = [
    { workspace_id: "ws-dead", cwd: "/repo-1", archived_at: "2026-01-01T00:00:00Z" },
  ] as never;

  const state = makeBaseState({
    selectedHostId: "host-a",
    selectedAgentId: "ag-1",
    isDraftNewSession: false,
    sidePanelScopeKey: "host-a::ag-1",
    hostDetails: { "host-a": detailA as never },
    archivedSubagents: {
      "host-a::ag-1::child-alive": true,
    },
    sidePanelClosedTabs: [
      {
        id: "tab:peer:host-a::peer-dead",
        kind: "peer",
        title: "Dead Peer",
        hostId: "host-a",
        parentHostId: "host-a",
        peerAgentId: "peer-dead",
      },
      {
        id: "tab:subagent:agent:host-a:child-alive",
        kind: "subagent",
        title: "Archived Sub",
        hostId: "host-a",
        parentHostId: "host-a",
        parentAgentId: "ag-1",
        childAgentId: "child-alive",
      },
      {
        id: "tab:board:host-a:ws-dead",
        kind: "board",
        title: "Dead Board",
        hostId: "host-a",
        workspaceId: "ws-dead",
      },
      {
        id: "tab:files",
        kind: "files",
        title: "Files",
        hostId: "host-a",
        agentId: "ag-1",
        cwd: "/repo-1",
      },
    ],
  });

  const reopened = applyReopenClosedSidePanelTab(state);
  assert.equal(reopened.reopenedTab?.id, "tab:files");
  assert.equal(reopened.state.activeSidePanelTabId, "tab:files");
  assert.equal(reopened.state.sidePanelClosedTabs.length, 0);
});

it("resolveActiveFileTargetScope stays on active cross-host agent instead of climbing to parent host", () => {
  const hostParent = makeHostDetail("host-parent", [
    { agent_id: "root-agent", cwd: "/home/ec2-user/Code/orbit" },
  ]);
  const hostChild = makeHostDetail("host-child", [
    {
      agent_id: "child-agent",
      cwd: "/Users/alice/projects/mobile",
      parent_host_id: "host-parent",
      parent_agent_id: "root-agent",
    },
  ]);

  const snap = {
    selectedHostId: "host-child",
    selectedAgentId: "child-agent",
    isDraftNewSession: false,
    selectedWorkspaceCwd: "/home/ec2-user/Code/orbit",
    hostDetails: {
      "host-parent": hostParent as never,
      "host-child": hostChild as never,
    },
  };

  assert.deepEqual(resolveCurrentTabScope(snap), {
    hostId: "host-parent",
    agentId: "root-agent",
    cwd: "/home/ec2-user/Code/orbit",
  });
  assert.deepEqual(resolveActiveFileTargetScope(snap), {
    hostId: "host-child",
    agentId: "child-agent",
    cwd: "/Users/alice/projects/mobile",
  });
});

it("Desktop multi-host MarkdownLinkProvider & file-open callsites forward hostId and cwd consistently", () => {
  const srcRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
  const read = (rel: string) => readFileSync(resolve(srcRoot, rel), "utf8");

  assert.match(
    read("components/artifacts/artifacts-tab.tsx"),
    /<MarkdownLinkProvider\s+hostId=\{hostId\}\s+cwd=\{cwd\}>/,
  );
  assert.match(
    read("components/stage/plan-review-card.tsx"),
    /<MarkdownLinkProvider\s+hostId=\{hostId\}\s+cwd=\{cwd\}>[\s\S]{0,120}<MarkdownBlocksView/,
  );
  assert.match(
    read("components/side-panel/workspace-board-tab.tsx"),
    /<MarkdownLinkProvider\s+hostId=\{hostId\}\s+cwd=\{rootCwd\s*\|\|\s*undefined\}>[\s\S]{0,120}<MarkdownBlocksView/,
  );
  assert.match(
    read("components/stage/stage-tool-renderers.tsx"),
    /<MarkdownLinkProvider\s+hostId=\{hostId\}\s+cwd=\{cwd\}>[\s\S]{0,120}<MarkdownBlocksView/,
  );
  assert.match(
    read("components/stage/stage-prompt-controls.tsx"),
    /<MarkdownLinkProvider[\s\S]{0,180}resolvedSourceHostId[\s\S]{0,180}resolvedSourceAgent\?\.cwd[\s\S]{0,180}<MarkdownBlocksView\s+blocks=\{item\.blocks\}\s+bubble/,
  );
  assert.match(
    read("components/stage/subagents-track.tsx"),
    /<MarkdownLinkProvider\s+hostId=\{targetHost\}\s+cwd=\{effectiveLinkCwd\}>[\s\S]{0,120}<LazyMarkdownMessageBody/,
  );
  assert.match(
    read("components/stage/stage-turn-card.tsx"),
    /<MarkdownLinkProvider\s+hostId=\{targetHostId\}\s+cwd=\{effectiveLinkCwd\}>[\s\S]{0,120}<MarkdownBlocksView\s+blocks=\{parsedBlocks\}/,
  );
  const launchpad = read("components/side-panel/side-panel-launchpad.tsx");
  assert.match(
    launchpad,
    /orbitActions\.openFileInSidePanel\(filePath,\s*\{\s*hostId:\s*selectedHostId\s*\?\?\s*undefined,\s*cwd:\s*cwd\s*\|\|\s*undefined/,
  );
  assert.match(
    launchpad,
    /makeFilePrefetchProps\(file\.path,\s*\{\s*hostId:\s*selectedHostId\s*\?\?\s*undefined,\s*cwd:\s*cwd\s*\|\|\s*undefined/,
  );
});

it("formats and parses multi-thread side-question scope keys and tab titles", () => {
  assert.equal(sideQuestionStateScopeKey("h1::ag1", null), "h1::ag1");
  assert.equal(sideQuestionStateScopeKey("h1::ag1", "  "), "h1::ag1");
  assert.equal(sideQuestionStateScopeKey("h1::ag1", "sq_1"), "h1::ag1::sq:sq_1");
  assert.deepEqual(parseSideQuestionStateScopeKey("h1::ag1"), {
    baseScope: "h1::ag1",
    threadKey: null,
  });
  assert.deepEqual(parseSideQuestionStateScopeKey("h1::ag1::sq:sq_1"), {
    baseScope: "h1::ag1",
    threadKey: "sq_1",
  });
  assert.equal(sideQuestionTabId(null), "tab:side_question");
  assert.equal(sideQuestionTabId("sq_1"), "tab:side_question:sq_1");
  assert.equal(
    sideQuestionTabStateKey({
      hostId: "h1",
      agentId: "ag1",
      sideQuestionThreadKey: "sq_1",
    }),
    "h1::ag1::sq:sq_1",
  );
  assert.equal(formatSideQuestionTabTitle(""), "Side Question");
  assert.equal(formatSideQuestionTabTitle("  Why   did tests fail?  "), "Why did tests fail?");
  const longTitle = formatSideQuestionTabTitle("A very long question about caching behavior in sidebar");
  assert.ok(longTitle.endsWith("…"));
  assert.equal(Array.from(longTitle).length, 26);

  const collected = collectSideQuestionsForBaseScope(
    {
      "h1::ag1::sq:sq_1": [
        {
          id: "e1",
          question: "First",
          answer: "A1",
          blocks: [],
          status: "done",
          error: null,
          createdAtMs: 100,
          providerLabel: "Claude",
        },
      ],
      "h1::ag1::sq:sq_2": [
        {
          id: "e2",
          question: "Second",
          answer: "A2",
          blocks: [],
          status: "done",
          error: null,
          createdAtMs: 200,
          providerLabel: "Claude",
        },
      ],
      "h1::ag_other::sq:sq_3": [
        {
          id: "e3",
          question: "Other agent",
          answer: "A3",
          blocks: [],
          status: "done",
          error: null,
          createdAtMs: 300,
          providerLabel: "Claude",
        },
      ],
    },
    "h1::ag1",
  );
  assert.deepEqual(
    collected.map((c) => [c.entry.id, c.threadKey]),
    [
      ["e2", "sq_2"],
      ["e1", "sq_1"],
    ],
  );
});

it("migrates ::sq: multi-thread side-question maps during draft promotion and optimistic remap, and preserves sideQuestionThreadKey in persistence", () => {
  const entryDraft: SideQuestionEntry = {
    id: "sq-draft",
    question: "Draft side question",
    answer: "Answer",
    blocks: [],
    status: "done",
    error: null,
    createdAtMs: 10,
    providerLabel: "Claude",
  };
  const draftState = makeBaseState({
    selectedHostId: "host-a",
    selectedAgentId: null,
    isDraftNewSession: true,
    sidePanelOpen: true,
    sidePanelScopeKey: "draft::host-a",
    sidePanelTabs: [
      {
        id: "tab:side_question:sq_d1",
        kind: "side_question",
        title: "Draft side question",
        hostId: "host-a",
        agentId: null,
        cwd: "/repo-a",
        sideQuestionThreadKey: "sq_d1",
      },
    ],
    activeSidePanelTabId: "tab:side_question:sq_d1",
    sideQuestionsByScope: { "draft::host-a::sq:sq_d1": [entryDraft] },
    sideQuestionDrafts: { "draft::host-a::sq:sq_d1": "follow-up" },
    sideQuestionQuotesByScope: {
      "draft::host-a::sq:sq_d1": [{ label: "main.rs", content: "fn main() {}", path: "main.rs", start_line: 1 }],
    },
  });

  const promoted = promoteDraftSidePanelScope(draftState, "host-a", "opt_1", "/repo-a");
  assert.equal(promoted.sideQuestionsByScope["host-a::opt_1::sq:sq_d1"]?.length, 1);
  assert.equal(promoted.sideQuestionsByScope["draft::host-a::sq:sq_d1"], undefined);
  assert.equal(promoted.sideQuestionDrafts["host-a::opt_1::sq:sq_d1"], "follow-up");
  assert.equal(promoted.sideQuestionQuotesByScope["host-a::opt_1::sq:sq_d1"]?.length, 1);
  assert.equal(promoted.sidePanelTabs[0].sideQuestionThreadKey, "sq_d1");

  const remapped = remapOptimisticSidePanelScopes(promoted, "host-a", { opt_1: "ag_real" });
  assert.equal(remapped.sideQuestionsByScope["host-a::ag_real::sq:sq_d1"]?.length, 1);
  assert.equal(remapped.sideQuestionsByScope["host-a::opt_1::sq:sq_d1"], undefined);
  assert.equal(remapped.sideQuestionDrafts["host-a::ag_real::sq:sq_d1"], "follow-up");

  // Persistence roundtrip preserves sideQuestionThreadKey.
  const storage = new Map<string, string>();
  const prevWin = (globalThis as { window?: unknown }).window;
  (globalThis as { window?: unknown }).window = {
    localStorage: {
      getItem: (k: string) => storage.get(k) ?? null,
      setItem: (k: string, v: string) => storage.set(k, v),
      removeItem: (k: string) => storage.delete(k),
    },
  };
  try {
    savePersistedSidePanelSnapshots(remapped, window.localStorage);
    const hydrated = loadPersistedSidePanelSnapshots(window.localStorage);
    assert.equal(
      hydrated["host-a::ag_real"]?.tabs[0]?.sideQuestionThreadKey,
      "sq_d1",
    );
  } finally {
    (globalThis as { window?: unknown }).window = prevWin;
  }
});

it("renders two SideQuestionTab instances under the same parent session with isolated thread entries", async () => {
  const { SideQuestionTab } = await server.ssrLoadModule(
    "/src/components/side-panel/side-question-tab.tsx",
  );
  const { getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");

  const detailA = makeHostDetail("host-a", [
    { agent_id: "agent-a", cwd: "/repo-a", workspace_id: "ws-a", provider_label: "Claude A" },
  ]);
  const q1: SideQuestionEntry = {
    id: "sq-1",
    question: "Thread one unique question",
    answer: "Answer one",
    blocks: [],
    status: "done",
    error: null,
    createdAtMs: 1,
    providerLabel: "Claude",
  };
  const q2: SideQuestionEntry = {
    id: "sq-2",
    question: "Thread two unique question",
    answer: "Answer two",
    blocks: [],
    status: "done",
    error: null,
    createdAtMs: 2,
    providerLabel: "Claude",
  };

  Object.assign(getOrbitState(), {
    selectedHostId: "host-a",
    selectedAgentId: "agent-a",
    selectedWorkspaceCwd: "/repo-a",
    isDraftNewSession: false,
    hostDetails: { "host-a": detailA },
    sideQuestionsByScope: {
      "host-a::agent-a::sq:t1": [q1],
      "host-a::agent-a::sq:t2": [q2],
    },
    sideQuestionDrafts: {
      "host-a::agent-a::sq:t1": "",
      "host-a::agent-a::sq:t2": "",
    },
  });

  const tab1: SidePanelTab = {
    id: "tab:side_question:t1",
    kind: "side_question",
    title: "Thread one unique question",
    hostId: "host-a",
    agentId: "agent-a",
    cwd: "/repo-a",
    sideQuestionThreadKey: "t1",
  };
  const tab2: SidePanelTab = {
    id: "tab:side_question:t2",
    kind: "side_question",
    title: "Thread two unique question",
    hostId: "host-a",
    agentId: "agent-a",
    cwd: "/repo-a",
    sideQuestionThreadKey: "t2",
  };

  const html1 = renderToStaticMarkup(createElement(SideQuestionTab, { tab: tab1 }));
  assert.match(html1, /Thread one unique question/);
  assert.doesNotMatch(html1, /Thread two unique question/);

  const html2 = renderToStaticMarkup(createElement(SideQuestionTab, { tab: tab2 }));
  assert.match(html2, /Thread two unique question/);
  assert.doesNotMatch(html2, /Thread one unique question/);
});

it("never inherits another host's agent for detached terminal files", () => {
  const state = makeBaseState({ selectedHostId: "host-b", selectedAgentId: "agent-c", sidePanelScopeKey: "host-b::agent-c" });
  const next = applyOpenSidePanelTab(state, {
    id: "detached", kind: "file", title: "file", filePath: "file", hostId: "host-a", cwd: "/repo-a",
  });
  const tab = next.sidePanelTabs.find(t => t.id === "detached");
  assert.equal(tab?.hostId, "host-a");
  assert.equal(tab?.agentId, null);
});

it("rejects home resolution after A → B and A → B → A even with identical directories", async () => {
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
  const { resolveHostHomeDir, writeTerminalInput, startTerminal } = orbitIpc;
  const tabs = ["a", "b"].map((key, i) => ({
    key, hostId: "host-a", terminalId: key, slot: i + 1, title: "sh", cwd: "/home/user",
  }));
  const state = makeBaseState({ terminalTabs: tabs, activeTerminalTabKey: "a" });
  state.hostDetails["host-a"].terminals = tabs.map(t => ({ terminal_id: t.key, cwd: t.cwd } as never));
  Object.assign(getOrbitState(), state);
  let writes = 0;
  let starts = 0;
  try {
    orbitIpc.writeTerminalInput = async () => { writes++; };
    orbitIpc.startTerminal = async () => { starts++; };
    for (const back of [false, true]) {
      orbitActions.setActiveTerminalTab("a");
      const epoch = orbitActions.getTerminalInputEpoch();
      const composer = orbitActions.getInputScopeEpoch();
      let finish!: (home: string) => void;
      orbitIpc.resolveHostHomeDir = () => new Promise<string>(resolve => { finish = resolve; });
      const pending = orbitActions.runCommandInTerminal("pwd", { cwd: "~" });
      orbitActions.setActiveTerminalTab("b");
      assert.equal(orbitActions.getTerminalInputEpoch(), epoch + 1);
      if (back) {
        orbitActions.setActiveTerminalTab("a");
        assert.equal(orbitActions.getTerminalInputEpoch(), epoch + 2);
      }
      assert.equal(orbitActions.getInputScopeEpoch(), composer);
      finish("/home/user");
      assert.equal(await pending, false);
      assert.equal(writes, 0);
      assert.equal(starts, 0);
    }
  } finally {
    Object.assign(orbitIpc, { resolveHostHomeDir, writeTerminalInput, startTerminal });
  }
});

it("preserves pending and detached slots when native attachment runs out of slots", async () => {
  const { createTerminalSlice } = await server.ssrLoadModule("/src/state/slices/terminal-slice.ts");
  const previous = Object.getOwnPropertyDescriptor(globalThis, "window");
  const calls: string[] = [];
  const toasts: string[] = [];
  const tab = { key: "a", hostId: "host-a", terminalId: "a", slot: 1, title: "sh", cwd: "/" };
  const state = makeBaseState({ activeTerminalTabKey: "a", terminalTabs: [
    tab, { ...tab, key: "pending", terminalId: null, slot: 2 },
  ] });
  const detachedTerminalIds = new Set(["host-a::other"]);
  try {
    Object.defineProperty(globalThis, "window", { configurable: true, value: {
      __TAURI_INTERNALS__: { async invoke(command: string) {
        calls.push(command);
        if (command === "ensure_terminal_slot") throw Error("no available terminal slot");
      } },
    } });
    const slice = createTerminalSlice({
      detachedTerminalIds, getState: () => state, getInputScopeEpoch: () => 1, getTerminalInputEpoch: () => 1, isDisposed: () => false,
      setState(update: (s: OrbitUiState) => OrbitUiState) { Object.assign(state, update(state)); },
      notifyToast(message: string) { toasts.push(message); },
      actions: { openTerminalTab() { assert.fail("opened unattached terminal"); } },
    });
    await slice.attachExistingTerminal("host-a", "other", "/", "sh");
    assert.deepEqual(calls, ["ensure_terminal_slot"]);
    assert.equal(state.activeTerminalTabKey, "a");
    assert.deepEqual(state.terminalTabs.map(t => t.key), ["a", "pending"]);
    assert.ok(detachedTerminalIds.has("host-a::other"));
    assert.equal(toasts.length, 1);
    assert.match(toasts[0], /Could not attach terminal.*no available terminal slot/);
  } finally {
    if (previous) Object.defineProperty(globalThis, "window", previous);
    else Reflect.deleteProperty(globalThis, "window");
  }
});

it("keeps spawn requests separate and rechecks the confirmed shell before writing", async () => {
  const { createTerminalSlice } = await server.ssrLoadModule("/src/state/slices/terminal-slice.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
  const { startTerminal, writeTerminalInput, resolveHostHomeDir } = orbitIpc;
  const previous = Object.getOwnPropertyDescriptor(globalThis, "window");
  const confirmations: string[] = [];
  const toasts: string[] = [];
  const writes: string[][] = [];
  const state = makeBaseState();
  const attach = (id: string, cwd: string) => {
    state.terminalTabs = [{ key: "slot", hostId: "host-a", terminalId: id, slot: 1, title: "sh", cwd }];
    state.activeTerminalTabKey = "slot";
    state.hostDetails["host-a"].terminals = [{ terminal_id: id, cwd } as never];
  };
  try {
    Object.defineProperty(globalThis, "window", { configurable: true, value: {
      setTimeout, clearTimeout, confirm: (label: string) => { confirmations.push(label); return true; },
    } });
    orbitIpc.startTerminal = async () => {};
    orbitIpc.writeTerminalInput = async (...args: string[]) => { writes.push(args); };
    const slice = createTerminalSlice({
      getState: () => state, isDisposed: () => false, getInputScopeEpoch: () => 1, getTerminalInputEpoch: () => 1,
      actions: { openTerminalTab() {} }, notifyToast(message: string) { toasts.push(message); },
    });
    const first = slice.runCommandInTerminal("first", { cwd: "/a" });
    const second = slice.runCommandInTerminal("second", { cwd: "/b" });
    attach("unrelated", "/other");
    slice.onTerminalTabAttached("host-a", "slot", "unrelated");
    assert.equal(confirmations.length, 0);
    attach("second-shell", "/b");
    slice.onTerminalTabAttached("host-a", "slot", "second-shell");
    attach("first-shell", "/a");
    slice.onTerminalTabAttached("host-a", "slot", "first-shell");
    assert.deepEqual(await Promise.all([first, second]), [true, false]);
    assert.deepEqual(writes, [["host-a", "first-shell", "first\r"]]);
    assert.match(confirmations[0], /second$/);
    assert.match(confirmations[1], /first$/);
    for (const sep of ["\r", "\n", "\u2028", "\u2029", "\x1b", "\x07", "\x85"]) {
      assert.equal(await slice.runCommandInTerminal("a" + sep + "b", { cwd: "/a" }), false);
    }
    assert.equal(writes.length, 1);
    toasts.length = 0;
    orbitIpc.resolveHostHomeDir = async () => "/a";
    orbitIpc.writeTerminalInput = async () => { throw Error("unattached"); };
    assert.equal(await slice.runCommandInTerminal("echo ok", { cwd: "~" }), false);
    assert.equal(toasts.length, 1);
    assert.match(toasts[0], /unattached/);
    const detail = JSON.parse(JSON.stringify(state.hostDetails["host-a"]));
    assert.ok(!("home_dir" in detail) && !("home_dir" in detail.host));
    detail.workspaces[0].cwd = "C:\\Users\\Bob\\repo";
    detail.workspaces[1].cwd = "C:\\Users\\Bob";
    state.hostDetails["host-a"] = detail;
    attach("bob", "C:\\Users\\Bob");
    const starts: string[] = [];
    orbitIpc.startTerminal = async (_host: string, cwd: string) => { starts.push(cwd); };
    orbitIpc.writeTerminalInput = async (...args: string[]) => { writes.push(args); };
    for (const missing of [null, "", "/", "relative", new Error("offline")]) {
      orbitIpc.resolveHostHomeDir = async () => {
        if (missing instanceof Error) throw missing;
        return missing;
      };
      assert.equal(await slice.runCommandInTerminal("pwd", { cwd: "~" }), false);
    }
    assert.deepEqual(starts, []);
    assert.equal(writes.length, 1);
    orbitIpc.resolveHostHomeDir = async (host: string) => {
      assert.equal(host, "host-a");
      return "C:\\Users\\Alice";
    };
    const root = slice.runCommandInTerminal("pwd", { cwd: "~" });
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(starts, ["C:\\Users\\Alice"]);
    attach("alice", "C:\\Users\\Alice");
    slice.onTerminalTabAttached("host-a", "slot", "alice");
    assert.equal(await root, true);
    assert.deepEqual(writes.at(-1), ["host-a", "alice", "pwd\r"]);
    const home = slice.runCommandInTerminal("pwd", { cwd: "~/proj" });
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(starts.at(-1), "C:/Users/Alice/proj");
    attach("fallback", "C:\\Users\\Alice");
    slice.onTerminalTabAttached("host-a", "slot", "fallback");
    assert.equal(confirmations.length, 3);
    attach("project", "C:\\Users\\Alice\\proj");
    slice.onTerminalTabAttached("host-a", "slot", "project");
    assert.equal(await home, true);
    assert.deepEqual(writes.at(-1), ["host-a", "project", "pwd\r"]);
  } finally {
    orbitIpc.resolveHostHomeDir = resolveHostHomeDir;
    orbitIpc.startTerminal = startTerminal;
    orbitIpc.writeTerminalInput = writeTerminalInput;
    if (previous) Object.defineProperty(globalThis, "window", previous);
    else Reflect.deleteProperty(globalThis, "window");
  }
});

it("marks an older joined upgrade failed and dispatches the fleet target on retry", async () => {
  const { createUpdaterSlice } = await server.ssrLoadModule("/src/state/slices/updater-slice.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
  const original = { ...orbitIpc };
  let state = makeBaseState({ appVersion: "3.0.0" });
  const host = { ...state.hostDetails["host-a"].host, is_local: false, daemon_protocol_version: 5,
    daemon_version: "1.0.0" };
  state.fleet = { ...state.fleet, hosts: [host] };
  const calls: string[] = [];
  let version = "1.0.0";
  const refreshes: string[] = [];
  try {
    orbitIpc.getHostDetail = async () => ({ host: { ...host, daemon_version: version }, revision: calls.length });
    orbitIpc.upgradeHostDaemonOverWire = async (_id: string, target: string) => {
      calls.push(target);
      version = target;
    };
    orbitIpc.connectHost = async () => {};
    orbitIpc.refreshHost = async (id: string) => { refreshes.push(id); };
    const actions = { reloadFleetAndHosts: async () => {} };
    const slice = createUpdaterSlice({
      getState: () => state,
      setState: (update: (s: OrbitUiState) => OrbitUiState) => { state = update(state); },
      notifyToast() {}, actions,
    });
    Object.assign(actions, slice, { checkFleetUpdates: async () => null });
    const older = slice.upgradeHostDaemon("host-a", { targetVersion: "2.0.0" });
    await slice.upgradeAllConnectedHosts({ includeDesktopApp: false });
    assert.ok((await older).ok);
    assert.equal(state.hostUpgradeStates["host-a"].status, "failed");
    assert.equal(state.hostUpgradeStates["host-a"].toVersion, "3.0.0");
    await slice.retryFailedFleetHosts();
    assert.deepEqual(calls, ["2.0.0", "3.0.0"]);
    assert.deepEqual(refreshes, ["host-a", "host-a"]);
    assert.equal(state.hostUpgradeStates["host-a"].status, "done");
  } finally { Object.assign(orbitIpc, original); }
});

it("localizes structured CLI statuses and legacy flags without displaying native messages", async () => {
  const { cliInstallHint } = await server.ssrLoadModule("/src/components/settings/general-section.tsx");
  const { ensureAllLocalesLoaded, getI18nHandle } = await server.ssrLoadModule("/src/lib/i18n/index.ts");
  const dictionaries = await ensureAllLocalesLoaded();
  for (const locale of Object.keys(dictionaries)) {
    const { t } = getI18nHandle(locale);
    const paths = { path: "/bin/orbit", dir: "/bin" };
    const result = { installed_path: paths.path, bin_dir: paths.dir, message: "UNTRANSLATED" };
    for (const [status, flags, expected] of [
      ["installed_manual_path_required", {}, t("shell.cliManual", paths)],
      ["already_on_path", { already_on_path: true }, t("shell.cliReady", paths)],
      ["installed_and_added_to_path", { added_to_path: true }, t("shell.cliAdded", paths) + " " + t("shell.cliRestart")],
    ] as const) {
      assert.equal(cliInstallHint({ ...result, status }, t), expected);
      assert.equal(cliInstallHint({ ...result, ...flags }, t), expected);
    }
  }
});

it("tracks pane, panel and terminal ownership even when React batches transitions", async () => {
  const { terminalOwnerChanged } = await server.ssrLoadModule("/src/state/slices/terminal-slice.ts");
  const state = makeBaseState({ activeTerminalTabKey: "tab",
    terminalTabs: [{ key: "tab", hostId: "host-a", terminalId: "one", slot: 1, title: "sh", cwd: "/" }] });
  assert.equal(terminalOwnerChanged(state, { ...state }), false);
  for (const change of [{ selectedHostId: "host-b" }, { activeTerminalTabKey: "other" }, { sidePanelOpen: !state.sidePanelOpen },
    { activeSidePanelTabId: "other" }, { terminalTabs: [{ ...state.terminalTabs[0], terminalId: "two" }] }]) {
    assert.equal(terminalOwnerChanged(state, { ...state, ...change }), true);
  }
});

it("styles all independent native overflow regions in the remaining seven views", () => {
  for (const view of ["layout/workspace-session-directory", "composer/composer-branch-pill", "side-panel/subagent-tab",
    "artifacts/artifact-sandbox-frame", "sidebar/remote-folder-picker-dialog", "settings/host-personal-router-section",
    "viewers/media-player"]) {
    const source = readFileSync(new URL("../components/" + view + ".tsx", import.meta.url), "utf8");
    const regions = source.split("\n").filter(line => /overflow-(?:[xy]-)?auto/.test(line));
    assert.ok(regions.length);
    for (const line of regions) assert.match(line, /orbit-native-scroll/, view);
  }
});

it("persists both Windows shortcut assignments together or neither", async () => {
  const { createPreferencesSlice } = await server.ssrLoadModule("/src/state/slices/preferences-slice.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
  const { swapShortcutBinding } = await server.ssrLoadModule("/src/lib/shortcut-registry.ts");
  const original = orbitIpc.updateUiPreferences;
  const patches: unknown[] = [];
  let state = makeBaseState();
  try {
    orbitIpc.updateUiPreferences = async (patch: unknown) => { patches.push(patch); };
    const slice = createPreferencesSlice({
      getState: () => state,
      setState: (update: (s: OrbitUiState) => OrbitUiState) => { state = update(state); },
    });
    const swapped = swapShortcutBinding("quick_open_file", "Mod+K", "command_palette", {}, false);
    slice.setCustomKeybindings(swapped);
    const expected = { quick_open_file: "Mod+K", command_palette: "Mod+P" };
    assert.deepEqual(state.customKeybindings, expected);
    slice.setCustomKeybindings({ quick_open_file: "Mod+B", command_palette: "Mod+Q" });
    assert.deepEqual(state.customKeybindings, expected);
    assert.deepEqual(patches, [{ custom_keybindings: expected }]);
  } finally {
    orbitIpc.updateUiPreferences = original;
  }
});

for (const change of ["A → B", "A → B → A", "workspace", "terminal", "active key", "dispose"]) {
  it(`ignores successful native slot allocation after ${change}`, async () => {
    const { createTerminalSlice } = await server.ssrLoadModule("/src/state/slices/terminal-slice.ts");
    const previous = Object.getOwnPropertyDescriptor(globalThis, "window");
    const state = makeBaseState({ sidePanelOpen: false });
    const detachedTerminalIds = new Set(["host-a::other"]);
    let scope = 0;
    let owner = 0;
    let disposed = false;
    let resolveSlot!: (slot: number) => void;
    const calls: string[] = [];
    try {
      Object.defineProperty(globalThis, "window", { configurable: true, value: {
        __TAURI_INTERNALS__: { invoke(command: string) {
          calls.push(command);
          return new Promise<number>(resolve => { resolveSlot = resolve; });
        } },
      } });
      const slice = createTerminalSlice({
        detachedTerminalIds, getState: () => state, getInputScopeEpoch: () => scope,
        getTerminalInputEpoch: () => owner, isDisposed: () => disposed,
        setState() { assert.fail("stale tab mutation"); },
        notifyToast() { assert.fail("stale toast"); },
        actions: { openTerminalTab() { assert.fail("stale panel mutation"); } },
      });
      const pending = slice.attachExistingTerminal("host-a", "other", "/", "sh");
      assert.deepEqual(calls, ["ensure_terminal_slot"]);
      if (change.startsWith("A")) {
        state.selectedHostId = "host-b";
        scope++;
        owner++;
        if (change.endsWith("A")) {
          state.selectedHostId = "host-a";
          scope++;
          owner++;
        }
      } else if (change === "workspace") scope++;
      else if (change === "terminal") owner++;
      else if (change === "active key") state.activeTerminalTabKey = "new";
      else disposed = true;
      const key = state.activeTerminalTabKey;
      resolveSlot(3);
      await pending;
      assert.deepEqual([...detachedTerminalIds], ["host-a::other"]);
      assert.equal(state.activeTerminalTabKey, key);
      assert.equal(state.sidePanelOpen, false);
    } finally {
      if (previous) Object.defineProperty(globalThis, "window", previous);
      else Reflect.deleteProperty(globalThis, "window");
    }
  });
}

it("switches hosts only for explicit reattachment to an existing fleet host", async () => {
  const { createTerminalSlice } = await server.ssrLoadModule("/src/state/slices/terminal-slice.ts");
  const state = makeBaseState();
  state.fleet.hosts = [state.hostDetails["host-b"].host];
  const detachedTerminalIds = new Set(["host-b::other"]);
  const slice = createTerminalSlice({
    detachedTerminalIds, getState: () => state, getInputScopeEpoch: () => 1,
    getTerminalInputEpoch: () => 1, isDisposed: () => false,
    setState(update: (s: OrbitUiState) => OrbitUiState) { Object.assign(state, update(state)); },
    actions: {
      selectHost(id: string) { state.selectedHostId = id; },
      closeSettings() {},
      openTerminalTab() { state.sidePanelOpen = true; },
    },
  });
  await slice.attachExistingTerminal("host-b", "other", "/", "sh", 3);
  await slice.reattachTerminalFromDetachedWindow("missing", "other", "/", "sh", 3);
  assert.equal(state.selectedHostId, "host-a");
  assert.ok(detachedTerminalIds.has("host-b::other"));
  await slice.reattachTerminalFromDetachedWindow("host-b", "other", "/", "sh", 3);
  assert.equal(state.selectedHostId, "host-b");
  assert.equal(state.activeTerminalTabKey, "host-b::slot-3");
  assert.equal(detachedTerminalIds.size, 0);
  assert.equal(state.sidePanelOpen, true);
});

it("keeps terminal surfaces intact and reports native handoff failures in the originating window", async () => {
  const { createTerminalSlice } = await server.ssrLoadModule("/src/state/slices/terminal-slice.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
  const { openDetachedTerminalWindow, reattachDetachedTerminal } = orbitIpc;
  const tab = { key: "a", hostId: "host-a", terminalId: "a", slot: 1, title: "sh", cwd: "/" };
  const state = makeBaseState({ activeTerminalTabKey: "a", terminalTabs: [tab] });
  const detachedTerminalIds = new Set(["host-a::other"]);
  const toasts: string[] = [];
  const slice = createTerminalSlice({
    detachedTerminalIds, getState: () => state, getInputScopeEpoch: () => 1, isDisposed: () => false,
    setState() { assert.fail("mutated terminal state"); },
    notifyToast(message: string) { toasts.push(message); },
  });
  try {
    orbitIpc.openDetachedTerminalWindow = async () => { throw Error("no available terminal slot"); };
    orbitIpc.reattachDetachedTerminal = async () => { throw Error("event delivery failed"); };
    await slice.detachTerminalTab("a", "a");
    assert.match(toasts[0], /Could not open terminal in a separate window.*no available terminal slot/);
    const banner = await slice.requestTerminalReattach("host-a", "other", "sh", "/");
    assert.match(banner, /Could not return terminal to the main window.*event delivery failed/);
    assert.equal(toasts.length, 1);
    assert.deepEqual([...detachedTerminalIds], ["host-a::other"]);
    assert.deepEqual(state.terminalTabs, [tab]);
    assert.equal(state.activeTerminalTabKey, "a");
  } finally {
    Object.assign(orbitIpc, { openDetachedTerminalWindow, reattachDetachedTerminal });
  }
});

it("acknowledges detached reattachment only after main-window tab commit and rejects stale/failed deliveries", async () => {
  const { createTerminalSlice, handleIncomingReattachTerminalEvent } = await server.ssrLoadModule(
    "/src/state/slices/terminal-slice.ts",
  );
  const previous = Object.getOwnPropertyDescriptor(globalThis, "window");
  const state = makeBaseState({ sidePanelOpen: false });
  state.fleet.hosts = [state.hostDetails["host-a"].host, state.hostDetails["host-b"].host];
  const detachedTerminalIds = new Set(["host-a::other"]);
  let scope = 0;
  let owner = 0;
  let resolveSlot!: (slot: number) => void;
  let rejectSlot!: (err: Error) => void;
  const acks: Array<{ requestId: string; ok: boolean; error: string | null | undefined }> = [];
  try {
    Object.defineProperty(globalThis, "window", {
      configurable: true,
      value: {
        __TAURI_INTERNALS__: {
          invoke(command: string) {
            if (command === "ensure_terminal_slot") {
              return new Promise<number>((resolve, reject) => {
                resolveSlot = resolve;
                rejectSlot = reject;
              });
            }
            return Promise.resolve(null);
          },
        },
      },
    });
    const slice = createTerminalSlice({
      detachedTerminalIds,
      getState: () => state,
      getInputScopeEpoch: () => scope,
      getTerminalInputEpoch: () => owner,
      isDisposed: () => false,
      setState(update: (s: OrbitUiState) => OrbitUiState) {
        Object.assign(state, update(state));
      },
      notifyToast() {},
      actions: {
        selectHost(id: string) {
          state.selectedHostId = id;
        },
        closeSettings() {},
        openTerminalTab() {
          state.sidePanelOpen = true;
        },
      },
    });

    const reattach = (h: string, tid: string, cwd: string, title: string, slot?: number | null) =>
      slice.reattachTerminalFromDetachedWindow(h, tid, cwd, title, slot);
    const recordAck = (requestId: string, ok: boolean, error?: string | null) => {
      acks.push({ requestId, ok, error });
    };

    // 1. Successful event emission followed by host switch during deferred native allocation => ack(false) & detached retained
    const pendingStale = handleIncomingReattachTerminalEvent(
      { request_id: "req-stale", host_id: "host-a", terminal_id: "other", title: "sh", cwd: "/", slot: 3 },
      { isActive: () => true, reattach, ack: recordAck },
    );
    state.selectedHostId = "host-b";
    scope += 1;
    owner += 1;
    resolveSlot(3);
    const staleOutcome = await pendingStale;
    assert.equal(staleOutcome.ok, false);
    assert.equal(acks.length, 1);
    assert.equal(acks[0].requestId, "req-stale");
    assert.equal(acks[0].ok, false);
    assert.ok(acks[0].error);
    assert.ok(detachedTerminalIds.has("host-a::other"));
    assert.equal(state.sidePanelOpen, false);

    // 2. Native slot allocation failure => ack(false) & detached retained
    const pendingFail = handleIncomingReattachTerminalEvent(
      { request_id: "req-fail", host_id: "host-a", terminal_id: "other", title: "sh", cwd: "/", slot: 3 },
      { isActive: () => true, reattach, ack: recordAck },
    );
    rejectSlot(new Error("no available terminal slot"));
    const failOutcome = await pendingFail;
    assert.equal(failOutcome.ok, false);
    assert.equal(acks[1].requestId, "req-fail");
    assert.equal(acks[1].ok, false);
    assert.match(String(acks[1].error), /no available terminal slot/);
    assert.ok(detachedTerminalIds.has("host-a::other"));

    // 3. Missing host or inactive listener => immediate ack(false)
    await handleIncomingReattachTerminalEvent(
      { request_id: "req-missing", host_id: "ghost", terminal_id: "other", title: "sh", cwd: "/" },
      { isActive: () => true, reattach, ack: recordAck },
    );
    assert.equal(acks[2].requestId, "req-missing");
    assert.equal(acks[2].ok, false);

    await handleIncomingReattachTerminalEvent(
      { request_id: "req-inactive", host_id: "host-a", terminal_id: "other", title: "sh", cwd: "/" },
      {
        isActive: () => false,
        reattach: () => assert.fail("should not invoke reattach when inactive"),
        ack: recordAck,
      },
    );
    assert.equal(acks[3].requestId, "req-inactive");
    assert.equal(acks[3].ok, false);

    // 4. Successful commit => ack(true) AFTER tab & panel state commit
    const pendingOk = handleIncomingReattachTerminalEvent(
      { request_id: "req-ok", host_id: "host-a", terminal_id: "other", title: "sh", cwd: "/", slot: 3 },
      {
        isActive: () => true,
        reattach,
        ack: (requestId: string, ok: boolean, error?: string | null) => {
          // Tab and panel state must already be committed before ack(true) fires.
          assert.equal(state.activeTerminalTabKey, "host-a::slot-3");
          assert.equal(state.sidePanelOpen, true);
          assert.equal(detachedTerminalIds.has("host-a::other"), false);
          acks.push({ requestId, ok, error });
        },
      },
    );
    resolveSlot(3);
    const okOutcome = await pendingOk;
    assert.equal(okOutcome.ok, true);
    assert.equal(acks[4].requestId, "req-ok");
    assert.equal(acks[4].ok, true);
    assert.equal(acks[4].error, null);
  } finally {
    if (previous) Object.defineProperty(globalThis, "window", previous);
    else Reflect.deleteProperty(globalThis, "window");
  }
});

it("blocks Markdown Run in Terminal while native stream is errored or fails before queued write, then succeeds after retry", async () => {
  const { createTerminalSlice } = await server.ssrLoadModule("/src/state/slices/terminal-slice.ts");
  const { createXtermStreamController } = await server.ssrLoadModule("/src/lib/xterm-subscription.ts");
  const { queueTerminalWrite } = await server.ssrLoadModule("/src/lib/terminal-paste.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
  const originalWrite = orbitIpc.writeTerminalInput;

  const writes: Array<{ hostId: string; terminalId: string; data: string }> = [];
  const toasts: string[] = [];
  const state = makeBaseState({
    selectedHostId: "host-a",
    selectedWorkspaceCwd: "/repo",
    sidePanelOpen: true,
    activeSidePanelTabId: "terminal",
    activeTerminalTabKey: "host-a::slot-1",
    terminalTabs: [
      { key: "host-a::slot-1", hostId: "host-a", terminalId: "term-1", slot: 1, title: "sh", cwd: "/repo" },
    ],
  });
  state.hostDetails["host-a"].terminals = [
    { terminal_id: "term-1", cwd: "/repo", title: "sh" } as never,
  ];

  let attempt = 0;
  const controller = createXtermStreamController({
    isTauri: true,
    hostId: "host-a",
    terminalId: "term-1",
    slot: 1,
    detached: false,
    subscribeBinary: async () => {
      attempt += 1;
      if (attempt === 1 || attempt === 3) {
        throw new Error("no available terminal slot");
      }
      return `sub-${attempt}`;
    },
    unsubscribeBinary: () => {},
    subscribeLegacySlot: () => assert.fail("must not subscribe legacy slot in Tauri"),
    onChunk: () => {},
    onStateChange: () => {},
  });

  try {
    orbitIpc.writeTerminalInput = async (hostId: string, terminalId: string, data: string) => {
      writes.push({ hostId, terminalId, data });
    };
    const slice = createTerminalSlice({
      detachedTerminalIds: new Set<string>(),
      getState: () => state,
      getInputScopeEpoch: () => 1,
      getTerminalInputEpoch: () => 1,
      isDisposed: () => false,
      setState(update: (s: OrbitUiState) => OrbitUiState) {
        Object.assign(state, update(state));
      },
      notifyToast(message: string) {
        toasts.push(message);
      },
      actions: {
        openTerminalTab() {
          state.sidePanelOpen = true;
        },
      },
    });

    // 1. Initial native subscription fails -> Markdown Run in Terminal must refuse before writing.
    controller.start();
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(controller.getState().status, "error");

    const blocked = await slice.runCommandInTerminal("pwd", { execute: true, cwd: "/repo" });
    assert.equal(blocked, false);
    assert.deepEqual(writes, []);
    assert.equal(toasts.length, 1);
    assert.match(toasts[0], /Could not connect to terminal output stream.*no available terminal slot/);

    // 2. Retry succeeds -> Markdown Run in Terminal executes cleanly.
    controller.retry();
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(controller.getState().status, "ready");

    const delivered = await slice.runCommandInTerminal("pwd", { execute: true, cwd: "/repo" });
    assert.equal(delivered, true);
    assert.deepEqual(writes, [{ hostId: "host-a", terminalId: "term-1", data: "pwd\r" }]);

    // 3. Stream fails while a write is queued ahead -> queued execution re-checks readiness and refuses.
    let releaseBlocker!: () => void;
    const blocker = queueTerminalWrite(
      "host-a",
      "term-1",
      () => new Promise<boolean>((resolve) => {
        releaseBlocker = () => resolve(true);
      }),
    );
    const queuedRun = slice.runCommandInTerminal("ls", { execute: true, cwd: "/repo" });
    controller.retry(); // attempt 3 rejects -> status becomes "error" before queuedRun executes
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(controller.getState().status, "error");
    releaseBlocker();
    await blocker;
    const midQueueResult = await queuedRun;
    assert.equal(midQueueResult, false);
    assert.deepEqual(writes, [{ hostId: "host-a", terminalId: "term-1", data: "pwd\r" }]);
  } finally {
    controller.dispose();
    orbitIpc.writeTerminalInput = originalWrite;
  }
});

it("restores the oldest side question tab when leaving an uncached session at capacity", () => {
  let state = makeBaseState();
  const first = state.sidePanelScopeKey;
  for (let i = 0; i <= SIDE_PANEL_MAX_SCOPES; i++) {
    state = applyOpenSidePanelTab(state, {
      id: sideQuestionTabId("t1"), kind: "side_question", title: "Question " + i,
      hostId: "host-a", agentId: state.selectedAgentId, sideQuestionThreadKey: "t1",
    });
    if (i === SIDE_PANEL_MAX_SCOPES) break;
    const agent = "ag-" + i;
    state = switchSidePanelScope(state, "host-a::" + agent, { now: i + 1 });
    state = { ...state, selectedAgentId: agent };
  }

  const restored = switchSidePanelScope(state, first, { now: 1000 });
  assert.equal(restored.activeSidePanelTabId, sideQuestionTabId("t1"));
  assert.equal(restored.sidePanelTabs[0].title, "Question 0");
  assert.equal(Object.keys(restored.sidePanelByScope).length, SIDE_PANEL_MAX_SCOPES);
  const saved = serializeSidePanelPersistence(restored, 1001).byScope;
  assert.equal(Object.keys(saved).length, SIDE_PANEL_MAX_SCOPES);
  assert.equal(saved["host-a::agent-a"].tabs[0].title, "Question 0");
  assert.equal(saved["host-a::ag-0"], undefined);
});

it("remaps cross-host subagent IDs only on the host that confirmed the ID", () => {
  const child: SidePanelTab = {
    id: "tab:subagent:agent:host-b:opt_1", kind: "subagent", title: "Worker",
    hostId: "host-b", parentHostId: "host-a", agentId: "opt_1",
    parentAgentId: "opt_1", childAgentId: "opt_1",
  };
  const parent = "host-a::opt_1";
  const live = makeBaseState({
    selectedAgentId: "opt_1", sidePanelScopeKey: parent, sidePanelOpen: true,
    sidePanelTabs: [child], activeSidePanelTabId: child.id,
    sidePanelClosedTabs: [{ ...child, id: "tab:subagent:call:previous" }],
  });
  const cached = switchSidePanelScope(live, "host-b::agent-c");
  const mapped = remapOptimisticSidePanelScopes(cached, "host-b", { opt_1: "remote" });
  const restored = switchSidePanelScope(mapped, parent);
  assert.equal(restored.activeSidePanelTabId, "tab:subagent:agent:host-b:remote");
  for (const tab of [restored.sidePanelTabs[0], restored.sidePanelClosedTabs[0]]) {
    assert.equal(sidePanelTabScopeKey(tab), parent);
    assert.equal(tab.parentAgentId, "opt_1");
    assert.equal(tab.childAgentId, "remote");
  }

  const local = remapOptimisticSidePanelScopes(live, "host-a", { opt_1: "local" });
  assert.equal(local.sidePanelScopeKey, "host-a::local");
  assert.equal(sidePanelTabScopeKey(local.sidePanelTabs[0]), "host-a::local");
  assert.equal(local.sidePanelTabs[0].childAgentId, "opt_1");
  assert.equal(local.activeSidePanelTabId, child.id);
});

it("prunes archived children from a saved split without disturbing the live session", () => {
  const child: SidePanelTab = {
    id: "tab:subagent:agent:host-a:child-a1", kind: "subagent", title: "Worker",
    hostId: "host-a", parentHostId: "host-a", parentAgentId: "agent-a", childAgentId: "child-a1",
  };
  const question: SidePanelTab = {
    id: sideQuestionTabId("t1"), kind: "side_question", title: "Question",
    hostId: "host-a", agentId: "agent-a", sideQuestionThreadKey: "t1",
  };
  const cached = switchSidePanelScope(makeBaseState({
    sidePanelOpen: true, sidePanelTabs: [question, child], activeSidePanelTabId: child.id,
    sidePanelClosedTabs: [{ ...child, id: "tab:subagent:call:previous" }],
    sidePanelUnseenTabIds: [child.id, question.id],
    sidePanelSplit: { secondaryTabId: question.id, ratio: 0.4 },
  }), "host-a::agent-b");

  const archive = (state: OrbitUiState) =>
    removeSubagentTabsFromScopes(state, "host-a", "agent-a", [{ childAgentId: "child-a1" }]);
  const next = archive(cached);
  const saved = next.sidePanelByScope["host-a::agent-a"];
  assert.deepEqual(saved.tabs, [question]);
  assert.deepEqual(saved.closedTabs, []);
  assert.deepEqual(saved.unseenTabIds, [question.id]);
  assert.equal(saved.activeTabId, question.id);
  assert.equal(saved.split, null);
  assert.equal(saved.open, true);
  assert.equal(next.sidePanelTabs, cached.sidePanelTabs);
  assert.equal(archive(next), next);
  assert.deepEqual(dropSidePanelScopes(cached, new Set(["host-a::child-a1"])), next);
  assert.equal(dropSidePanelScopes(cached, new Set(["host-b::child-a1"])), cached);
});

it("does not restore an empty panel after its last tab is archived while collapsed", () => {
  const child: SidePanelTab = {
    id: "tab:subagent:agent:host-a:child-a1", kind: "subagent", title: "Worker",
    hostId: "host-a", parentHostId: "host-a", parentAgentId: "agent-a", childAgentId: "child-a1",
  };
  const compact = makeBaseState({
    isCompactViewport: true, sidePanelOpen: false, sidePanelCollapsedByResize: true,
    sidePanelTabs: [child], activeSidePanelTabId: child.id,
  });
  const remove = (state: OrbitUiState) => dropSidePanelScopes(state, new Set(["host-a::child-a1"]));
  const empty = remove(compact);
  assert.equal(serializeSidePanelPersistence(empty).byScope["host-a::agent-a"], undefined);
  assert.equal(empty.sidePanelCollapsedByResize, false);
  assert.equal(empty.sidePanelUserDismissed, false);

  const question: SidePanelTab = {
    id: sideQuestionTabId("t1"), kind: "side_question", title: "Question",
    hostId: "host-a", agentId: "agent-a", sideQuestionThreadKey: "t1",
  };
  const remaining = remove({ ...compact, sidePanelTabs: [question, child] });
  assert.equal(remaining.sidePanelCollapsedByResize, true);
  assert.equal(remaining.activeSidePanelTabId, question.id);
  assert.equal(serializeSidePanelPersistence(remaining).byScope["host-a::agent-a"].open, true);
});
