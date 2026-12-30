import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { createServer, type ViteDevServer } from "vite";
import type { HostDetailView } from "../lib/orbit-ipc.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const desktopSrcDir = path.resolve(__dirname, "..");

function makeHostDetail(overrides: Partial<HostDetailView> = {}): HostDetailView {
  return {
    revision: 1,
    host: {
      host_id: "local",
      display_name: "Local Mac",
      connection_state: "online_direct",
      daemon_version: "0.9.9",
      daemon_protocol_version: 1,
      client_protocol_version: 1,
      available_providers: ["claude_code", "codex"],
      is_local: true,
      agent_count: 1,
      running_count: 0,
      pending_approval_count: 0,
      endpoint_summary: "127.0.0.1:6868",
    } as unknown as HostDetailView["host"],
    discovered_projects: [{ path: "/repo", name: "repo" } as HostDetailView["discovered_projects"][number]],
    directory_listing: null,
    models_by_provider: {},
    workspaces: [
      {
        workspace_id: "ws-1",
        title: "Main",
        cwd: "/repo",
        updated_at: "2026-11-25T00:00:00Z",
        is_worktree: false,
      } as HostDetailView["workspaces"][number],
    ],
    agents: [
      {
        agent_id: "ag-1",
        workspace_id: "ws-1",
        title: "Session 1",
        cwd: "/repo",
        provider: "claude_code",
        provider_label: "Claude Code",
        status_label: "Idle",
        is_running: false,
        is_awaiting_permission: false,
        latest_seq: 10,
        updated_at_rfc3339: "2026-11-25T00:00:00Z",
      } as HostDetailView["agents"][number],
    ],
    last_created_agent_id: null,
    replaced_optimistic_agents: {},
    quotas: [],
    provider_catalogs: [{ provider: "claude_code", models: [] } as unknown as NonNullable<HostDetailView["provider_catalogs"]>[number]],
    terminals: [{ terminal_id: "t-1", cwd: "/repo", title: "zsh" } as HostDetailView["terminals"][number]],
    active_terminal_id: "t-1",
    active_terminal_slot: 0,
    profiles: [{ id: "p-1", name: "Default" } as unknown as NonNullable<HostDetailView["profiles"]>[number]],
    managed_skills: [{ slug: "skill-a" } as NonNullable<HostDetailView["managed_skills"]>[number]],
    acp_agents: [{ id: "acp-1" } as unknown as NonNullable<HostDetailView["acp_agents"]>[number]],
    artifacts: [{ artifact_id: "art-1", workspace_id: "ws-1" } as NonNullable<HostDetailView["artifacts"]>[number]],
    workspace_scripts: { "/repo": [{ name: "dev", command: "npm run dev" } as NonNullable<HostDetailView["workspace_scripts"]>[string][number]] },
    workspace_boards: {
      "ws-1": { workspace_id: "ws-1", revision: 1, content: "# Board 1" } as NonNullable<HostDetailView["workspace_boards"]>[string],
      "ws-2": { workspace_id: "ws-2", revision: 2, content: "# Board 2" } as NonNullable<HostDetailView["workspace_boards"]>[string],
    },
    git_repos_by_cwd: {
      "/repo": { is_git_repo: true, nested_git_repos: [] } as unknown as NonNullable<HostDetailView["git_repos_by_cwd"]>[string],
    },
    ...overrides,
  };
}

let server: ViteDevServer;
before(async () => {
  server = await createServer({
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
});
after(async () => {
  await server?.close();
});

describe("stabilizeHostDetail structural sharing", () => {
  it("returns prev directly when deserialized heartbeat is structurally identical", async () => {
    const { stabilizeHostDetail } = await server.ssrLoadModule("/src/state/slices/fleet-slice.ts");
    const prev = makeHostDetail();
    const cloned: HostDetailView = JSON.parse(JSON.stringify(prev));
    const stabilized = stabilizeHostDetail(prev, cloned);
    assert.strictEqual(stabilized, prev);
  });

  it("reuses unchanged sub-field references across heartbeats when agents/revision change", async () => {
    const { stabilizeHostDetail } = await server.ssrLoadModule("/src/state/slices/fleet-slice.ts");
    const prev = makeHostDetail();
    const next: HostDetailView = JSON.parse(JSON.stringify(prev));
    next.revision = 2;
    next.agents[0].latest_seq = 11;
    next.host.last_ping_ms = 12;
    next.workspace_boards!["ws-1"].content = "# Board 1 updated";

    const stabilized = stabilizeHostDetail(prev, next);
    assert.notStrictEqual(stabilized, prev);
    assert.notStrictEqual(stabilized.agents, prev.agents);
    assert.strictEqual(stabilized.agents[0].latest_seq, 11);

    // Unchanged sub-fields preserve referential equality
    assert.strictEqual(stabilized.host.available_providers, prev.host.available_providers);
    assert.strictEqual(stabilized.provider_catalogs, prev.provider_catalogs);
    assert.strictEqual(stabilized.managed_skills, prev.managed_skills);
    assert.strictEqual(stabilized.profiles, prev.profiles);
    assert.strictEqual(stabilized.acp_agents, prev.acp_agents);
    assert.strictEqual(stabilized.artifacts, prev.artifacts);
    assert.strictEqual(stabilized.terminals, prev.terminals);
    assert.strictEqual(stabilized.workspace_scripts, prev.workspace_scripts);
    assert.strictEqual(stabilized.git_repos_by_cwd, prev.git_repos_by_cwd);

    // Record-level structural sharing keeps untouched keys referentially identical
    assert.notStrictEqual(stabilized.workspace_boards, prev.workspace_boards);
    assert.notStrictEqual(stabilized.workspace_boards!["ws-1"], prev.workspace_boards!["ws-1"]);
    assert.strictEqual(stabilized.workspace_boards!["ws-2"], prev.workspace_boards!["ws-2"]);
  });

  it("handles array reordering, insertion, deletion, and record key deletion while preserving untouched refs", async () => {
    const { stabilizeHostDetail } = await server.ssrLoadModule("/src/state/slices/fleet-slice.ts");
    const ag2 = {
      agent_id: "ag-2",
      workspace_id: "ws-1",
      title: "Session 2",
      cwd: "/repo",
      provider: "codex",
      provider_label: "Codex",
      status_label: "Idle",
      is_running: false,
      is_awaiting_permission: false,
      latest_seq: 20,
      updated_at_rfc3339: "2026-11-25T00:01:00Z",
    } as HostDetailView["agents"][number];
    const prev = makeHostDetail({
      agents: [makeHostDetail().agents[0], ag2],
    });

    // 1. Reorder same-length array: must return new array, reusing both untouched agent objects
    const reordered: HostDetailView = JSON.parse(JSON.stringify(prev));
    reordered.agents.reverse();
    const stabReordered = stabilizeHostDetail(prev, reordered);
    assert.notStrictEqual(stabReordered.agents, prev.agents);
    assert.strictEqual(stabReordered.agents[0], prev.agents[1]);
    assert.strictEqual(stabReordered.agents[1], prev.agents[0]);

    // 2. Delete one key from workspace_boards: must return new record preserving surviving key ref
    const keyRemoved: HostDetailView = JSON.parse(JSON.stringify(prev));
    delete keyRemoved.workspace_boards!["ws-1"];
    const stabRemoved = stabilizeHostDetail(prev, keyRemoved);
    assert.notStrictEqual(stabRemoved.workspace_boards, prev.workspace_boards);
    assert.deepEqual(Object.keys(stabRemoved.workspace_boards!), ["ws-2"]);
    assert.strictEqual(stabRemoved.workspace_boards!["ws-2"], prev.workspace_boards!["ws-2"]);

    // 3. Length change (agent appended): existing agents preserve references
    const appended: HostDetailView = JSON.parse(JSON.stringify(prev));
    appended.agents.push({ ...ag2, agent_id: "ag-3", title: "Session 3" });
    const stabAppended = stabilizeHostDetail(prev, appended);
    assert.strictEqual(stabAppended.agents.length, 3);
    assert.strictEqual(stabAppended.agents[0], prev.agents[0]);
    assert.strictEqual(stabAppended.agents[1], prev.agents[1]);
  });
});

describe("Non-settings bug fix & DOM cleanliness guardrails", () => {
  it("guards measureTurn against stale/shrunk rows and wires observeOffsetWithBottomSeed across unified turn list virtualizers", () => {
    const sharedSrc = readFileSync(
      path.join(desktopSrcDir, "components/stage/use-turn-list-virtualizer.ts"),
      "utf8",
    );
    const sideSrc = readFileSync(path.join(desktopSrcDir, "components/stage/side-turn-list.tsx"), "utf8");
    const mainSrc = readFileSync(
      path.join(desktopSrcDir, "components/stage/virtualized-turn-list.tsx"),
      "utf8",
    );
    assert.match(sharedSrc, /const row = rowsRef\.current\[instance\.indexFromElement\(el\)\];\s*if \(!row\) return 0;/);
    assert.match(sharedSrc, /observeElementOffset:\s*observeOffsetWithBottomSeed/);
    assert.match(sideSrc, /\buseTurnListVirtualizer\(/);
    assert.match(mainSrc, /\buseTurnListVirtualizer\(/);
  });

  it("uses a native non-passive wheel listener in ImageLightbox", () => {
    const lightboxSrc = readFileSync(
      path.join(desktopSrcDir, "components/viewers/image-lightbox.tsx"),
      "utf8",
    );
    const panZoomSrc = readFileSync(path.join(desktopSrcDir, "lib/drag/use-pan-zoom.ts"), "utf8");
    assert.match(lightboxSrc, /\busePanZoom\(/);
    assert.doesNotMatch(lightboxSrc, /onWheel=/);
    assert.match(panZoomSrc, /addEventListener\("wheel",\s*handleWheel,\s*\{\s*passive:\s*false\s*\}\)/);
  });

  it("renders common.connecting instead of common.sync for connecting single host in FleetSidebar", () => {
    const src = readFileSync(path.join(desktopSrcDir, "components/sidebar/fleet-sidebar.tsx"), "utf8");
    assert.match(src, /fleetHealth\.connecting > 0\s*\?\s*t\("common\.connecting"\)/);
  });

  it("reuses precomputed subagentsOverride in selectPendingDecisions without recomputing", async () => {
    const { selectPendingDecisions, selectSessionSubagents } = await server.ssrLoadModule(
      "/src/state/selectors/session-selectors.ts",
    );
    const detail = makeHostDetail({
      agents: [
        {
          agent_id: "parent-1",
          workspace_id: "ws-1",
          title: "Parent",
          cwd: "/repo",
          provider: "claude_code",
          provider_label: "Claude Code",
          status_label: "Idle",
          is_running: false,
          is_awaiting_permission: false,
          latest_seq: 1,
          updated_at_rfc3339: "2026-11-25T00:00:00Z",
        } as HostDetailView["agents"][number],
        {
          agent_id: "child-1",
          parent_agent_id: "parent-1",
          workspace_id: "ws-1",
          title: "Child",
          cwd: "/repo",
          provider: "claude_code",
          provider_label: "Claude Code",
          status_label: "Waiting",
          is_running: false,
          is_awaiting_permission: true,
          latest_seq: 2,
          updated_at_rfc3339: "2026-11-25T00:00:01Z",
        } as HostDetailView["agents"][number],
      ],
      pending_permissions: [
        {
          agent_id: "child-1",
          agent_title: "Child",
          request_id: "req-1",
          title: "Run tests",
          detail: { kind: "shell", command: "npm test", cwd: "/repo", exit_code: null, output_preview: null },
          allowed_decisions: ["allow", "deny"],
          created_at: "2026-11-25T00:00:01Z",
        },
      ],
    });
    const state = {
      stages: {},
      hostDetails: { local: detail },
      fleet: { revision: 1, total_pending_approvals: 1, hosts: [detail.host], projects: [] },
      archivedSubagents: {},
    };
    const summary = selectSessionSubagents(state, "local", "parent-1");
    const decisions = selectPendingDecisions(state, "local", "parent-1", summary);
    assert.equal(decisions.totalCount, 1);
    assert.equal(decisions.subagentPermissions.length, 1);
    assert.equal(decisions.subagentPermissions[0].permission.request_id, "req-1");
  });

  it("stabilizes routing/readiness/install fields and short-circuits sidebar hostDetails equality on revision heartbeats", async () => {
    const { stabilizeHostDetail } = await server.ssrLoadModule("/src/state/slices/fleet-slice.ts");
    const { areSidebarHostDetailsEqual, capRecordEntries } = await server.ssrLoadModule(
      "/src/state/store-helpers.ts",
    );
    const prev = makeHostDetail({
      routing_ready_provider_count: 3,
      routing_distinct_family_count: 2,
      provider_readiness: [
        {
          kind: "codex",
          display_name: "Codex",
          installed: true,
          executable_path: "/usr/local/bin/codex",
          auth_status: "authenticated",
          install_hint: "",
          login_hint: "",
        },
      ],
      cli_install_jobs: [],
    });
    const heartbeat: HostDetailView = JSON.parse(JSON.stringify(prev));
    heartbeat.revision = 99;
    const stabilized = stabilizeHostDetail(prev, heartbeat);
    assert.notStrictEqual(stabilized, prev);
    assert.strictEqual(stabilized.provider_readiness, prev.provider_readiness);
    assert.strictEqual(stabilized.cli_install_jobs, prev.cli_install_jobs);

    // Sidebar/TopBar structural equality ignores pure `revision` bumps when navigation sub-fields are `===`
    assert.equal(
      areSidebarHostDetailsEqual({ local: prev }, { local: stabilized }),
      true,
    );

    const agentChanged: HostDetailView = JSON.parse(JSON.stringify(stabilized));
    agentChanged.revision = 100;
    agentChanged.agents[0].title = "Renamed";
    const stabilizedAgentChanged = stabilizeHostDetail(stabilized, agentChanged);
    assert.equal(
      areSidebarHostDetailsEqual({ local: stabilized }, { local: stabilizedAgentChanged }),
      false,
    );

    // capRecordEntries bounds record size while preserving pinned & touched keys
    const capped = capRecordEntries(
      { a: 1, b: 2, c: 3, d: 4 },
      3,
      "d",
      new Set(["a"]),
    );
    assert.deepEqual(Object.keys(capped), ["a", "c", "d"]);

    // Under cap, capRecordEntries preserves exact record reference identity (React 19 stability)
    const small = { a: 1, b: 2 };
    assert.strictEqual(capRecordEntries(small, 3, "b", new Set(["a"])), small);
  });

  it("verifies timeline stream coalescer, auto git refresh gates, and ABA-free file load sequencing with fake timers and deferred promises", async () => {
    const {
      createAutoGitRefreshGateController,
      createFileLoadSeqTracker,
      createTimelineStreamCoalescer,
    } = await server.ssrLoadModule("/src/state/store-helpers.ts");

    // Deterministic virtual clock + timer harness
    let nowMs = 1_000;
    let nextTimerId = 1;
    const timers = new Map<number, { dueAt: number; fn: () => void }>();
    const setTimer = (fn: () => void, ms: number) => {
      const id = nextTimerId++;
      timers.set(id, { dueAt: nowMs + Math.max(0, ms), fn });
      return id as unknown as ReturnType<typeof setTimeout>;
    };
    const clearTimer = (id: ReturnType<typeof setTimeout>) => {
      timers.delete(id as unknown as number);
    };
    const advanceBy = (deltaMs: number) => {
      const target = nowMs + deltaMs;
      while (true) {
        let nextId: number | null = null;
        let nextDue = Infinity;
        for (const [id, t] of timers.entries()) {
          if (t.dueAt <= target && t.dueAt < nextDue) {
            nextDue = t.dueAt;
            nextId = id;
          }
        }
        if (nextId === null) break;
        const entry = timers.get(nextId)!;
        timers.delete(nextId);
        nowMs = Math.max(nowMs, entry.dueAt);
        entry.fn();
      }
      nowMs = target;
    };

    // 1. Timeline stream coalescer: leading + trailing 32ms throttle, 128ms GC, and eviction identity isolation
    const dispatches: number[] = [];
    const coalescer = createTimelineStreamCoalescer({
      coalesceMs: 32,
      gcMs: 128,
      now: () => nowMs,
      setTimer,
      clearTimer,
    });
    coalescer.schedule("h1::ag1", () => dispatches.push(nowMs));
    assert.deepEqual(dispatches, [1_000]); // Leading edge dispatches immediately
    advanceBy(10);
    coalescer.schedule("h1::ag1", () => dispatches.push(nowMs));
    advanceBy(10);
    coalescer.schedule("h1::ag1", () => dispatches.push(nowMs));
    assert.deepEqual(dispatches, [1_000]); // Coalesced within 32ms window
    advanceBy(12); // t=1032 -> trailing edge fires without losing updates
    assert.deepEqual(dispatches, [1_000, 1_032]);
    assert.equal(coalescer.has("h1::ag1"), true);
    advanceBy(128); // Idle past 128ms cooldown -> GC deletes entry
    assert.equal(coalescer.has("h1::ag1"), false);
    assert.equal(coalescer.size(), 0);

    // Stage eviction cancels pending timer; immediate re-creation under same key is unaffected by stale callback
    const recreatedDispatches: string[] = [];
    coalescer.schedule("h1::ag_evict", () => recreatedDispatches.push("first-lead"));
    advanceBy(5);
    coalescer.schedule("h1::ag_evict", () => recreatedDispatches.push("stale-trail"));
    coalescer.cancel("h1::ag_evict");
    coalescer.schedule("h1::ag_evict", () => recreatedDispatches.push("recreated-lead"));
    advanceBy(40);
    assert.deepEqual(recreatedDispatches, ["first-lead", "recreated-lead"]);
    advanceBy(130);
    assert.equal(coalescer.size(), 0);

    // 2. Auto Git refresh gate: preserves queued/in-flight across >30s, prunes idle past 30s, guards stale `.finally()`
    const gitRuns: string[] = [];
    let resolveInFlight!: () => void;
    let firstCall = true;
    const gitCtrl = createAutoGitRefreshGateController({
      idleGcMs: 30_000,
      maxEntries: 2,
      now: () => nowMs,
      setTimer,
      clearTimer,
    });
    gitCtrl.schedule("h1::/active", "/active", {
      delayMs: 100,
      minIntervalMs: 0,
      reason: "settled",
      run: async (cwd: string) => {
        gitRuns.push(cwd);
        if (firstCall) {
          firstCall = false;
          await new Promise<void>((resolve) => {
            resolveInFlight = resolve;
          });
        }
      },
    });
    advanceBy(100);
    assert.deepEqual(gitRuns, ["/active"]);
    assert.equal(gitCtrl.gates.get("h1::/active")?.inFlight, true);

    // Trigger while in-flight -> queued, NOT dropped, and NOT pruned even after 35s + >maxEntries idle gates
    gitCtrl.schedule("h1::/active", "/active", {
      delayMs: 50,
      minIntervalMs: 0,
      reason: "settled",
      run: async (cwd: string) => {
        gitRuns.push(`queued:${cwd}`);
      },
    });
    advanceBy(50);
    assert.equal(gitCtrl.gates.get("h1::/active")?.queued, true);

    // Create 2 idle gates that finish and age >30s
    for (const idle of ["h1::/idle1", "h1::/idle2"]) {
      gitCtrl.schedule(idle, idle.split("::")[1], {
        delayMs: 10,
        minIntervalMs: 0,
        reason: "settled",
        run: async () => {},
      });
    }
    advanceBy(10);
    await Promise.resolve();
    await Promise.resolve();
    advanceBy(31_000);
    // Pruning while `/active` is still in-flight must prune idle gates and KEEP `/active`!
    gitCtrl.pruneIdle(nowMs);
    assert.equal(gitCtrl.gates.has("h1::/active"), true);
    assert.ok(gitCtrl.gates.size <= 2);

    // Resolving the deferred in-flight Promise immediately runs the queued follow-up refresh
    resolveInFlight();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    assert.equal(gitRuns.length, 2);

    // Stale `.finally()` after `clear()` + re-creation under same key must NOT clobber new gate
    let resolveStale!: () => void;
    gitCtrl.schedule("h1::/race", "/race", {
      delayMs: 10,
      minIntervalMs: 0,
      reason: "settled",
      run: async () => {
        await new Promise<void>((r) => {
          resolveStale = r;
        });
      },
    });
    advanceBy(10);
    gitCtrl.clear();
    gitCtrl.schedule("h1::/race", "/race", {
      delayMs: 500,
      minIntervalMs: 0,
      reason: "settled",
      run: async () => {
        gitRuns.push("new-race");
      },
    });
    const newGate = gitCtrl.gates.get("h1::/race")!;
    resolveStale();
    await Promise.resolve();
    await Promise.resolve();
    assert.strictEqual(gitCtrl.gates.get("h1::/race"), newGate);
    assert.equal(newGate.inFlight, false);
    gitCtrl.clear();

    // 3. File load sequence tracker: out-of-order rejection, active pinning, and zero ABA after eviction
    const cachedFiles = new Set<string>(["h1::/cached.ts"]);
    const tracker = createFileLoadSeqTracker({
      maxEntries: 4,
      isKeyCached: (k: string) => cachedFiles.has(k),
    });
    const activeKey = "h1::/in-flight.ts";
    tracker.markActive(activeKey);
    const activeSeq = tracker.bump(activeKey);
    const victimKey = "h1::/victim.ts";
    const staleSeq = tracker.bump(victimKey);
    // Overflow tracker past maxEntries=4
    for (let i = 0; i < 8; i += 1) {
      tracker.bump(`h1::/other_${i}.ts`);
    }
    // Active in-flight key & cached file key MUST survive; idle victim key was evicted
    assert.equal(tracker.get(activeKey), activeSeq);
    assert.equal(tracker.get(victimKey), undefined);
    // Reopening victimKey gets a strictly larger monotonic seq (never resets to `staleSeq` -> zero ABA!)
    const reopenedSeq = tracker.bump(victimKey);
    assert.ok(reopenedSeq > staleSeq);
    assert.notEqual(reopenedSeq, staleSeq);
    tracker.unmarkActive(activeKey);
  });

  it("bounds gitReposCache across fleet-slice host-detail syncs while preserving reference equality on no-op heartbeats", async () => {
    const { createFleetSlice } = await server.ssrLoadModule("/src/state/slices/fleet-slice.ts");
    const {
      MAX_GIT_REPOS_CACHE_ENTRIES,
      createDefaultInitialState,
    } = await server.ssrLoadModule("/src/state/store-helpers.ts");
    const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");

    let current = createDefaultInitialState({}, "system", "light", {
      composerDrafts: {},
      slashDirectives: {},
      inlineMentions: {},
      contextItems: {},
      pastedAttachments: {},
      diffQuotes: {},
      sideQuestionDrafts: {},
    });
    current.selectedHostId = "h1";
    current.selectedWorkspaceCwd = "/pinned-active";
    current.sidePanelTabs = [
      {
        id: "tab:files",
        kind: "files",
        title: "Files",
        hostId: "h2",
        cwd: "/pinned-tab",
      },
    ];

    const fakeReposForHost = (hostId: string, cwds: string[]) => {
      const detail = makeHostDetail({
        host: {
          ...makeHostDetail().host,
          host_id: hostId,
        },
        git_repos_by_cwd: Object.fromEntries(
          cwds.map((cwd) => [
            cwd,
            {
              path: cwd,
              is_git_repo: true,
              git_branch: "main",
              nested_git_repos: [],
            },
          ]),
        ),
      });
      return detail;
    };

    const h1Cwds = [
      "/pinned-active",
      ...Array.from({ length: 24 }, (_, i) => `/h1/repo_${i}`),
    ];
    const h2Cwds = [
      "/pinned-tab",
      ...Array.from({ length: 24 }, (_, i) => `/h2/repo_${i}`),
    ];
    const detailsByHost: Record<string, HostDetailView> = {
      h1: fakeReposForHost("h1", h1Cwds),
      h2: fakeReposForHost("h2", h2Cwds),
    };

    const origGetHostDetail = orbitIpc.getHostDetail;
    const origGetFleet = orbitIpc.getFleetOverview;
    const origInspectGitRepos = orbitIpc.inspectGitRepos;
    let delayedH1Resolver: ((d: HostDetailView) => void) | null = null;
    orbitIpc.getHostDetail = async (hid: string) => {
      if (hid === "h1" && delayedH1Resolver === null && detailsByHost.h1.revision === 999) {
        return await new Promise<HostDetailView>((resolve) => {
          delayedH1Resolver = resolve;
        });
      }
      return detailsByHost[hid];
    };
    orbitIpc.getFleetOverview = async () => ({
      revision: 1,
      total_pending_approvals: 0,
      hosts: [detailsByHost.h1.host, detailsByHost.h2.host],
      projects: [],
    });
    orbitIpc.inspectGitRepos = async (_hid: string, p: string) => ({
      path: p,
      is_git_repo: true,
      git_branch: "feat/fresh",
      nested_git_repos: [],
    });
    try {
      const slice = createFleetSlice({
        actions: {
          refreshSidebarView() {},
          onTerminalTabAttached() {},
        },
        getState: () => current,
        setState: (fn: (s: typeof current) => typeof current) => {
          current = fn(current);
        },
        draftPersistence: { flushNow() {}, sync() {} },
        drainPromptQueueIfIdle: async () => {},
        flushPendingSeenMarks() {},
        notifyToast() {},
        dispatchDesktopNotification() {},
        maybeAutoSyncOutdatedHosts() {},
        markThreadSeenInCore() {},
        scheduleAutoRefreshGit() {},
        syncAttentionIndicators() {},
        lastReportedSeenSeq: new Map(),
        detachedTerminalIds: new Set(),
        notifiedApprovalAgents: new Set(),
        notifiedTerminalGoals: new Set(),
        trackNotifiedTerminalGoal() {},
        terminalChannels: new Map(),
        stagePullGates: new Map(),
        fleetSyncGate: { inFlight: false, queued: false, rafId: null },
        hostSyncGates: new Map(),
        sidebarSyncGate: { inFlight: false, queued: false, rafId: null },
        getPendingDraftCreate: () => null,
        setPendingDraftCreate() {},
      } as never);

      await slice.reloadHostDetail("h1", false);
      await slice.reloadHostDetail("h2", false);

      // Total entries across both hosts MUST be capped at MAX_GIT_REPOS_CACHE_ENTRIES (32)
      assert.equal(Object.keys(current.gitReposCache).length, MAX_GIT_REPOS_CACHE_ENTRIES);
      assert.ok(current.gitReposCache["h1::/pinned-active"], "selected workspace cwd pinned");
      assert.ok(current.gitReposCache["h2::/pinned-tab"], "open side-panel tab cwd pinned");

      // Alternating multi-host no-op heartbeats (h1 -> h2 -> h1) MUST preserve exact `===`
      // reference identity and NEVER churn locally evicted entries back and forth!
      const refAfterInitial = current.gitReposCache;
      detailsByHost.h1 = { ...detailsByHost.h1, revision: detailsByHost.h1.revision + 1 };
      await slice.reloadHostDetail("h1", false);
      assert.strictEqual(
        current.gitReposCache,
        refAfterInitial,
        "alternating unchanged h1 heartbeat must preserve gitReposCache reference identity",
      );
      detailsByHost.h2 = { ...detailsByHost.h2, revision: detailsByHost.h2.revision + 1 };
      await slice.reloadHostDetail("h2", false);
      assert.strictEqual(
        current.gitReposCache,
        refAfterInitial,
        "alternating unchanged h2 heartbeat must preserve gitReposCache reference identity",
      );

      // Delayed `reloadHostDetail` snapshot (missing `/fresh` and carrying stale `/pinned-active`)
      // MUST NOT delete or overwrite a fresher `inspectGitRepos` result!
      const staleSnapshot = fakeReposForHost("h1", h1Cwds);
      staleSnapshot.revision = 999;
      detailsByHost.h1 = staleSnapshot;
      const slowReload = slice.reloadHostDetail("h1", false);
      await slice.inspectGitRepos("h1", "/fresh");
      await slice.inspectGitRepos("h1", "/pinned-active");
      assert.equal(current.gitReposCache["h1::/fresh"]?.git_branch, "feat/fresh");
      assert.equal(current.gitReposCache["h1::/pinned-active"]?.git_branch, "feat/fresh");
      const resolveSlow = delayedH1Resolver as ((d: HostDetailView) => void) | null;
      assert.ok(resolveSlow, "slow reload must be in flight");
      resolveSlow(staleSnapshot);
      await slowReload;
      assert.equal(
        current.gitReposCache["h1::/fresh"]?.git_branch,
        "feat/fresh",
        "late host-detail snapshot must never delete fresher inspectGitRepos entry",
      );
      assert.equal(
        current.gitReposCache["h1::/pinned-active"]?.git_branch,
        "feat/fresh",
        "late host-detail snapshot must never overwrite fresher inspectGitRepos entry",
      );
    } finally {
      orbitIpc.getHostDetail = origGetHostDetail;
      orbitIpc.getFleetOverview = origGetFleet;
      orbitIpc.inspectGitRepos = origInspectGitRepos;
    }
  });

  it("protects mounted split/peer tabs and unconfirmed optimistic PRs in workspace-slice sessionCreatedPrs cap", async () => {
    const { createWorkspaceSlice } = await server.ssrLoadModule(
      "/src/state/slices/workspace-slice.ts",
    );
    const {
      MAX_SESSION_CREATED_PR_SCOPES,
      createDefaultInitialState,
    } = await server.ssrLoadModule("/src/state/store-helpers.ts");

    let current = createDefaultInitialState({}, "system", "light", {
      composerDrafts: {},
      slashDirectives: {},
      inlineMentions: {},
      contextItems: {},
      pastedAttachments: {},
      diffQuotes: {},
      sideQuestionDrafts: {},
    });
    current.selectedHostId = "h1";
    current.selectedAgentId = "ag_main";
    current.isDraftNewSession = false;
    current.sidePanelTabs = [
      {
        id: "tab:peer:h2::ag_peer_split",
        kind: "peer",
        title: "Peer Split",
        hostId: "h2",
        peerAgentId: "ag_peer_split",
      },
      {
        id: "tab:subagent:agent:h1:ag_sub_split",
        kind: "subagent",
        title: "Subagent",
        hostId: "h1",
        childAgentId: "ag_sub_split",
      },
    ];
    // Cached stage whose insights do NOT yet contain the optimistic PR
    current.stages = {
      "h1::ag_unconfirmed": {
        insights: { pull_requests: [] },
      } as never,
    };

    const slice = createWorkspaceSlice({
      actions: {},
      getState: () => current,
      setState: (fn: (s: typeof current) => typeof current) => {
        current = fn(current);
      },
      notifyToast() {},
    } as never);

    // Record optimistic PRs on main, split peer, split subagent, and unconfirmed cached stage first
    const recordFor = (hostId: string, agentId: string, url: string) => {
      current = { ...current, selectedHostId: hostId, selectedAgentId: agentId, isDraftNewSession: false };
      slice.recordSessionPullRequest({ url });
    };
    recordFor("h2", "ag_peer_split", "https://github.com/o/r/pull/2");
    recordFor("h1", "ag_sub_split", "https://github.com/o/r/pull/3");
    recordFor("h1", "ag_unconfirmed", "https://github.com/o/r/pull/4");
    recordFor("h1", "ag_main", "https://github.com/o/r/pull/1");

    // Overflow past MAX_SESSION_CREATED_PR_SCOPES with 70 unrelated unmounted sessions
    for (let i = 0; i < MAX_SESSION_CREATED_PR_SCOPES + 10; i += 1) {
      recordFor("h1", `ag_old_${i}`, `https://github.com/o/r/pull/${100 + i}`);
    }
    // Keep main session focused for final assertion check
    current = { ...current, selectedHostId: "h1", selectedAgentId: "ag_main", isDraftNewSession: false };

    assert.equal(Object.keys(current.sessionCreatedPrs).length, MAX_SESSION_CREATED_PR_SCOPES);
    assert.ok(current.sessionCreatedPrs["h2::ag_peer_split"], "mounted split peer tab PR pinned");
    assert.ok(current.sessionCreatedPrs["h1::ag_sub_split"], "mounted split subagent tab PR pinned");
    assert.ok(
      current.sessionCreatedPrs["h1::ag_unconfirmed"],
      "unconfirmed optimistic PR on cached stage pinned",
    );
    assert.equal(
      current.sessionCreatedPrs["h1::ag_old_0"],
      undefined,
      "oldest unmounted scope must be evicted",
    );
  });
});
