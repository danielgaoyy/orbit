import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type {
  AgentCardView,
  FleetSidebarView,
  HostCardView,
  HostDetailView,
  SidebarConversationView,
  SidebarProjectGroupView,
} from "../../lib/orbit-ipc.ts";
import {
  PINNED_MANUAL_ORDER_SCOPE,
  buildRunningParentThreadKeys,
  buildSidebarDisplayModel,
  collectVisibleSidebarThreads,
  compareAgentsByRecentHumanPrompt,
  sortWorkspaceGroupsByRecentHumanPrompt,
} from "./sidebar-model.ts";

function makeHost(id = "h1", name = "MacBook"): HostCardView {
  return {
    host_id: id,
    display_name: name,
    connection_state: "online_direct",
    daemon_version: "0.9.7",
    available_providers: ["claude_code"],
  } as unknown as HostCardView;
}

function makeAgent(id: string, title: string, overrides: Partial<AgentCardView> = {}): AgentCardView {
  return {
    agent_id: id,
    host_id: "h1",
    title,
    cwd: "/repo/orbit",
    provider: "claude_code",
    is_running: false,
    is_awaiting_permission: false,
    updated_at_rfc3339: "2026-11-23T12:00:00Z",
    status_label: "Idle",
    ...overrides,
  } as unknown as AgentCardView;
}

function makeConv(
  agent: AgentCardView,
  overrides: Partial<SidebarConversationView> = {},
): SidebarConversationView {
  return {
    host_id: "h1",
    agent,
    is_worktree: false,
    is_unread: false,
    ...overrides,
  } as unknown as SidebarConversationView;
}

describe("sidebar-model pure derivation & invariants", () => {
  it("matches curated group titles during fuzzy filtering and reveals their threads", () => {
    const a1 = makeAgent("a1", "Refactor SQLite queries");
    const a2 = makeAgent("a2", "Update README");
    const c1 = makeConv(a1);
    const c2 = makeConv(a2);

    const project: SidebarProjectGroupView = {
      id: "proj_1",
      host_id: "h1",
      name: "Orbit",
      primary_cwd: "/repo/orbit",
      directories: ["/repo/orbit"],
      conversations: [c1, c2],
      unclassified_conversations: [c2],
      workspaces: [
        {
          workspace_id: "ws_pay",
          title: "Payments Sprint",
          is_curated: true,
          conversations: [c1],
          peer_count: 1,
          has_conflict: false,
        },
      ],
    } as unknown as SidebarProjectGroupView;

    const sidebarView: FleetSidebarView = {
      needs_attention: [],
      pinned_conversations: [],
      projects: [project],
    } as unknown as FleetSidebarView;

    const model = buildSidebarDisplayModel({
      hosts: [makeHost()],
      sidebarView,
      hostDetails: {},
      archivedThreads: {},
      hiddenProjectKeys: {},
      threadCustomTitles: {},
      collapsedProjectIds: { proj_1: true },
      collapsedWorkspaceIds: { ws_pay: true },
      sidebarProjectSort: "recent",
      threadManualOrder: {},
      workspacePanel: "conversation",
      isDraftNewSession: false,
      selectedHostId: null,
      selectedAgentId: null,
      selectedWorkspaceCwd: null,
      expandedMoreProjects: {},
      filterQuery: "pay",
    });

    assert.equal(model.projectRenderModels.length, 1);
    assert.equal(model.projectRenderModels[0].collapsed, false);
    assert.equal(model.projectRenderModels[0].curatedWorkspaces.length, 1);
    assert.equal(model.projectRenderModels[0].curatedWorkspaces[0].wsCollapsed, false);
    assert.deepEqual(
      model.projectRenderModels[0].curatedWorkspaces[0].visiblePeers.map((c) => c.agent.agent_id),
      ["a1"],
    );
    assert.equal(model.projectRenderModels[0].unclassifiedConversations.length, 0);
  });

  it("deduplicates Needs Attention and Pinned threads from below and matches Cmd+1..9 visual order", () => {
    const aAttn = makeAgent("a_attn", "Needs approval", { is_awaiting_permission: true });
    const aPin = makeAgent("a_pin", "Pinned thread");
    const aGrp = makeAgent("a_grp", "Grouped thread");
    const aFlat = makeAgent("a_flat", "Flat thread");

    const cAttn = makeConv(aAttn);
    const cPin = makeConv(aPin);
    const cGrp = makeConv(aGrp);
    const cFlat = makeConv(aFlat);

    const sidebarView: FleetSidebarView = {
      needs_attention: [cAttn],
      pinned_conversations: [cAttn, cPin],
      projects: [
        {
          id: "proj_1",
          host_id: "h1",
          name: "Orbit",
          primary_cwd: "/repo/orbit",
          directories: ["/repo/orbit"],
          conversations: [cAttn, cPin, cGrp, cFlat],
          unclassified_conversations: [cAttn, cPin, cFlat],
          workspaces: [
            {
              workspace_id: "ws_1",
              title: "Group A",
              is_curated: true,
              conversations: [cGrp],
              peer_count: 1,
              has_conflict: false,
            },
          ],
        },
      ],
    } as unknown as FleetSidebarView;

    const baseInput = {
      hosts: [makeHost()],
      sidebarView,
      hostDetails: {},
      archivedThreads: {},
      hiddenProjectKeys: {},
      threadCustomTitles: {},
      collapsedProjectIds: {},
      collapsedWorkspaceIds: {},
      sidebarProjectSort: "recent" as const,
      threadManualOrder: {},
      workspacePanel: "conversation" as const,
      isDraftNewSession: false,
      selectedHostId: null,
      selectedAgentId: null,
      selectedWorkspaceCwd: null,
    };

    const model = buildSidebarDisplayModel({
      ...baseInput,
      expandedMoreProjects: {},
      filterQuery: "",
    });

    // Attention appears once; Pinned omits Attention; Projects omits both Attention & Pinned
    assert.deepEqual(
      model.filteredAttentionItems.map((i) => i.conv.agent.agent_id),
      ["a_attn"],
    );
    assert.deepEqual(
      model.filteredPinnedEntries.map((i) => i.conv.agent.agent_id),
      ["a_pin"],
    );
    assert.deepEqual(
      model.projectRenderModels[0].unclassifiedConversations.map((c) => c.agent.agent_id),
      ["a_flat"],
    );

    // Curated workspaces default to a collapsed single row unless explicitly expanded (`false`),
    // keeping full undeduplicated members in `allPeers` while skipping hidden rows in Cmd+1..9.
    assert.equal(model.projectRenderModels[0].curatedWorkspaces[0].wsCollapsed, true);
    assert.deepEqual(
      model.projectRenderModels[0].curatedWorkspaces[0].allPeers.map((c) => c.agent.agent_id),
      ["a_grp"],
    );
    const visibleDefault = collectVisibleSidebarThreads(baseInput);
    assert.deepEqual(
      visibleDefault.map((v) => v.agentId),
      ["a_attn", "a_pin", "a_flat"],
    );

    // Explicitly expanding the workspace reveals its members and includes them in Cmd+1..9 order
    const visibleExpanded = collectVisibleSidebarThreads({
      ...baseInput,
      collapsedWorkspaceIds: { ws_1: false },
    });
    assert.deepEqual(
      visibleExpanded.map((v) => v.agentId),
      ["a_attn", "a_pin", "a_grp", "a_flat"],
    );
  });

  it("resolves running parent threads from hostDetails & stageRunningSubagentMeta without touching stages", () => {
    const childRunning = makeAgent("child_1", "Subagent", {
      parent_agent_id: "parent_a",
      is_running: true,
      status_label: "Running",
    });
    const childDone = makeAgent("child_done", "Done subagent", {
      parent_agent_id: "parent_b",
      is_running: false,
      status_label: "Idle",
    });
    const childTimerWaiting = makeAgent("child_timer", "Timer subagent", {
      parent_agent_id: "parent_timer",
      is_running: false,
      has_background_tasks: true,
      has_armed_timers: true,
      status_label: "Waiting for 1 timer",
    });
    const childLegacyTimerWaiting = makeAgent("child_legacy_timer", "Legacy timer subagent", {
      parent_agent_id: "parent_legacy_timer",
      is_running: true,
      has_background_tasks: true,
      status_label: "Waiting for 1 timer",
    });

    const parentSettled = makeAgent("parent_settled", "Settled parent", {
      is_running: false,
      status_label: "Idle",
    });

    const hostDetails: Record<string, HostDetailView> = {
      h1: {
        agents: [childRunning, childDone, childTimerWaiting, childLegacyTimerWaiting, parentSettled],
        provider_subagents: {
          parent_c: [{ subagent_id: "ps_1", status: "running" }],
          parent_d: [{ subagent_id: "ps_2", status: "completed" }],
        },
      } as unknown as HostDetailView,
    };

    const runningKeys = buildRunningParentThreadKeys(hostDetails, {}, {
      "h1::parent_b": [{ child_agent_id: "child_done" }],
      "h1::parent_d": [{ provider_subagent_id: "ps_2" }],
      "h1::parent_e": [{ provider_subagent_id: "ps_unknown" }],
      "h1::parent_settled": [{ child_agent_id: "ag_archived_child_missing_from_snapshot" }],
    });

    assert.equal(runningKeys.has("h1::parent_a"), true);
    assert.equal(runningKeys.has("h1::parent_b"), false);
    assert.equal(runningKeys.has("h1::parent_c"), true);
    assert.equal(runningKeys.has("h1::parent_d"), false);
    assert.equal(runningKeys.has("h1::parent_e"), true);
    assert.equal(runningKeys.has("h1::parent_settled"), false);
    assert.equal(runningKeys.has("h1::parent_timer"), false);
    assert.equal(runningKeys.has("h1::parent_legacy_timer"), false);
  });

  it("honors pinned manual order independently of sidebarProjectSort and appends newly pinned threads in default order", () => {
    const a1 = makeAgent("p1", "Alpha");
    const a2 = makeAgent("p2", "Beta");
    const a3 = makeAgent("p3", "Gamma");
    const a4 = makeAgent("p4", "Delta");
    const a5 = makeAgent("p5", "Epsilon");

    const c1 = makeConv(a1);
    const c2 = makeConv(a2);
    const c3 = makeConv(a3);
    const c4 = makeConv(a4);
    const c5 = makeConv(a5);

    const sidebarView: FleetSidebarView = {
      needs_attention: [],
      pinned_conversations: [c1, c2, c3, c4, c5],
      projects: [
        {
          id: "proj_1",
          host_id: "h1",
          name: "Orbit",
          primary_cwd: "/repo/orbit",
          directories: ["/repo/orbit"],
          conversations: [c1, c2, c3, c4, c5],
          unclassified_conversations: [c1, c2, c3, c4, c5],
          workspaces: [],
        },
      ],
    } as unknown as FleetSidebarView;

    // Include a stale/unpinned key alongside explicit ordering for p3, p1, p2;
    // newly pinned p4 & p5 must append in their original default order.
    const manualPinned = ["h1::stale_removed", "h1::p3", "h1::p1", "h1::p2"];

    for (const sortMode of ["recent", "alphabetical", "manual"] as const) {
      const baseInput = {
        hosts: [makeHost()],
        sidebarView,
        hostDetails: {},
        archivedThreads: {},
        hiddenProjectKeys: {},
        threadCustomTitles: {},
        collapsedProjectIds: {},
        collapsedWorkspaceIds: {},
        sidebarProjectSort: sortMode,
        threadManualOrder: {
          [PINNED_MANUAL_ORDER_SCOPE]: manualPinned,
        },
        workspacePanel: "conversation" as const,
        isDraftNewSession: false,
        selectedHostId: null,
        selectedAgentId: null,
        selectedWorkspaceCwd: null,
      };

      const model = buildSidebarDisplayModel({
        ...baseInput,
        expandedMoreProjects: {},
        filterQuery: "",
      });

      assert.deepEqual(
        model.filteredPinnedEntries.map((entry) => entry.conv.agent.agent_id),
        ["p3", "p1", "p2", "p4", "p5"],
        `pinned order should hold under sortMode=${sortMode}`,
      );

      // Cmd+1..9 visible sequence should stay aligned with pinned manual order
      const visible = collectVisibleSidebarThreads(baseInput);
      assert.deepEqual(
        visible.map((v) => v.agentId),
        ["p3", "p1", "p2", "p4", "p5"],
        `Cmd+1..9 order should match pinned order under sortMode=${sortMode}`,
      );
    }
  });

  it("hides cross-host and orphaned subagents while keeping router-dispatched conversations visible", () => {
    const crossHostSub = makeAgent("sub_cross", "Remote Helper", {
      parent_agent_id: "conv_local",
      parent_host_id: "h1",
      labels: { "orbit.session_tier": "subagent" },
    });
    const orphanSub = makeAgent("sub_orphan", "Orphan Helper", {
      parent_agent_id: "conv_archived",
      labels: { "orbit.session_tier": "subagent" },
    });
    const routedConv = makeAgent("conv_routed", "Investigate Latency", {
      parent_agent_id: null,
      labels: {
        "orbit.routed_by_agent": "ag_router",
        "orbit.session_tier": "conversation",
      },
    });

    const sidebarView: FleetSidebarView = {
      revision: 1,
      launchpad_projects: [],
      needs_attention: [
        {
          host_id: "h2",
          is_pinned: false,
          is_unread: false,
          seen_seq: 0,
          is_worktree: false,
          agent: crossHostSub,
        },
      ],
      pinned_conversations: [
        {
          host_id: "h1",
          is_pinned: true,
          is_unread: false,
          seen_seq: 0,
          is_worktree: false,
          agent: orphanSub,
        },
      ],
      projects: [
        {
          id: "h2::/repo",
          host_id: "h2",
          name: "repo",
          is_home_workspace: false,
          primary_cwd: "/repo",
          directories: ["/repo"],
          git_branch: "main",
          is_git_repo: true,
          nested_git_repos: [],
          pinned_project_id: null,
          sort_weight_ms: 1000,
          sort_order_key: "h2::/repo",
          conversations: [
            {
              host_id: "h2",
              is_pinned: false,
              is_unread: false,
              seen_seq: 0,
              is_worktree: false,
              agent: crossHostSub,
            },
            {
              host_id: "h2",
              is_pinned: false,
              is_unread: false,
              seen_seq: 0,
              is_worktree: false,
              agent: orphanSub,
            },
            {
              host_id: "h2",
              is_pinned: false,
              is_unread: false,
              seen_seq: 0,
              is_worktree: false,
              agent: routedConv,
            },
          ],
          workspaces: [],
          unclassified_conversations: [],
        },
      ],
    };

    const model = buildSidebarDisplayModel({
      hosts: [
        { host_id: "h1", display_name: "Mac" } as HostCardView,
        { host_id: "h2", display_name: "Linux" } as HostCardView,
      ],
      sidebarView,
      hostDetails: {},
      archivedThreads: {},
      hiddenProjectKeys: {},
      threadCustomTitles: {},
      collapsedProjectIds: {},
      collapsedWorkspaceIds: {},
      sidebarProjectSort: "recent",
      threadManualOrder: {},
      workspacePanel: "conversation",
      isDraftNewSession: false,
      selectedHostId: "h2",
      selectedAgentId: "conv_routed",
      selectedWorkspaceCwd: "/repo",
      expandedMoreProjects: {},
      filterQuery: "",
    });

    assert.equal(model.filteredAttentionItems.length, 0);
    assert.equal(model.filteredPinnedEntries.length, 0);
    assert.deepEqual(
      model.projectRenderModels[0].visibleConversations.map((c) => c.agent.agent_id),
      ["conv_routed"],
    );
  });

  it("orders workspace peers and groups by last_human_prompt_at DESC with stable created_at fallback and ignores updated_at", () => {
    const peerNewerHuman = makeAgent("peer_newer_human", "Newer Human", {
      workspace_id: "ws_alpha",
      created_at_rfc3339: "2026-12-01T08:00:00Z",
      last_human_prompt_at_rfc3339: "2026-12-01T12:00:00Z",
      updated_at_rfc3339: "2026-12-01T12:01:00Z",
    });
    const peerWorkerNoisy = makeAgent("peer_worker_noisy", "Worker Noisy", {
      workspace_id: "ws_alpha",
      created_at_rfc3339: "2026-12-01T09:00:00Z",
      last_human_prompt_at_rfc3339: "2026-12-01T10:30:00Z",
      updated_at_rfc3339: "2026-12-01T15:30:00Z",
    });
    const peerLegacyFallback = makeAgent("peer_legacy_fallback", "Legacy Fallback", {
      workspace_id: "ws_alpha",
      created_at_rfc3339: "2026-12-01T09:30:00Z",
      last_human_prompt_at_rfc3339: null,
      updated_at_rfc3339: "2026-12-01T16:00:00Z",
    });
    const peerBeta = makeAgent("peer_beta", "Beta Peer", {
      workspace_id: "ws_beta",
      created_at_rfc3339: "2026-12-01T07:00:00Z",
      last_human_prompt_at_rfc3339: "2026-12-01T11:00:00Z",
      updated_at_rfc3339: "2026-12-01T16:30:00Z",
    });

    const sortedPeers = [peerLegacyFallback, peerWorkerNoisy, peerNewerHuman].sort(
      compareAgentsByRecentHumanPrompt,
    );
    assert.deepEqual(
      sortedPeers.map((a) => a.agent_id),
      ["peer_newer_human", "peer_worker_noisy", "peer_legacy_fallback"],
    );

    // Workspace groups sort by max member human prompt DESC, ignoring newer ws.updated_at from board/title edits
    const sortedGroups = sortWorkspaceGroupsByRecentHumanPrompt(
      [
        { workspace_id: "ws_empty", title: "Empty", updated_at: "2026-12-01T18:00:00Z" },
        { workspace_id: "ws_beta", title: "Beta", updated_at: "2026-12-01T17:00:00Z" },
        { workspace_id: "ws_alpha", title: "Alpha", updated_at: "2026-12-01T09:00:00Z" },
      ],
      [peerNewerHuman, peerWorkerNoisy, peerLegacyFallback, peerBeta],
    );
    assert.deepEqual(
      sortedGroups.map((g) => g.workspace_id),
      ["ws_alpha", "ws_beta", "ws_empty"],
    );
  });

  it("propagates multi-hop running descendants and ignores archived or closed/errored subagent lineage", () => {
    const root = makeAgent("root_ag", "Root");
    const mid = makeAgent("mid_ag", "Mid Subagent", {
      parent_agent_id: "root_ag",
      is_running: false,
      status_label: "Idle",
    });
    const leafRunning = makeAgent("leaf_ag", "Leaf Subagent", {
      parent_agent_id: "mid_ag",
      is_running: true,
      status_label: "Running",
    });
    const locallyArchivedChild = makeAgent("archived_local_child", "Archived Child", {
      parent_agent_id: "parent_arch",
      is_running: true,
      status_label: "Running",
    });
    const erroredParent = {
      ...makeAgent("parent_err", "Errored Parent"),
      status: { state: "error" },
    } as unknown as AgentCardView;

    const hostDetails: Record<string, HostDetailView> = {
      h1: {
        agents: [root, mid, leafRunning, locallyArchivedChild, erroredParent],
        provider_subagents: {
          parent_err: [{ subagent_id: "ps_stale", status: "running" }],
        },
      } as unknown as HostDetailView,
    };

    const runningKeys = buildRunningParentThreadKeys(
      hostDetails,
      {
        "h1::archived_local_child": {
          key: "h1::archived_local_child",
          hostId: "h1",
          agentId: "archived_local_child",
          archivedAtMs: 1,
        },
      },
      { "h1::parent_arch": [{ child_agent_id: "archived_local_child" }] },
    );

    assert.equal(runningKeys.has("h1::mid_ag"), true);
    assert.equal(runningKeys.has("h1::root_ag"), true);
    assert.equal(runningKeys.has("h1::parent_arch"), false);
    assert.equal(runningKeys.has("h1::parent_err"), false);
  });

  it("excludes automation-tier sessions from Sidebar projects, Needs Attention, and Pinned lists even when background is false", () => {
    const primary = makeAgent("ag_primary", "Primary Conversation");
    const autoTier = makeAgent("ag_auto", "Detached Automation", {
      background: false,
      labels: { "orbit.session_tier": "automation" },
    });
    const cPrimary = makeConv(primary);
    const cAuto = makeConv(autoTier);

    const sidebarView: FleetSidebarView = {
      needs_attention: [cAuto],
      pinned_conversations: [cAuto],
      projects: [
        {
          id: "proj_1",
          host_id: "h1",
          name: "Orbit",
          primary_cwd: "/repo/orbit",
          directories: ["/repo/orbit"],
          conversations: [cPrimary, cAuto],
          unclassified_conversations: [cPrimary, cAuto],
          workspaces: [],
        },
      ],
    } as unknown as FleetSidebarView;

    const model = buildSidebarDisplayModel({
      hosts: [makeHost()],
      sidebarView,
      hostDetails: {},
      archivedThreads: {},
      hiddenProjectKeys: {},
      threadCustomTitles: {},
      collapsedProjectIds: {},
      collapsedWorkspaceIds: {},
      sidebarProjectSort: "recent",
      threadManualOrder: {},
      workspacePanel: "conversation",
      isDraftNewSession: false,
      selectedHostId: null,
      selectedAgentId: null,
      selectedWorkspaceCwd: null,
      expandedMoreProjects: {},
      filterQuery: "",
    });

    assert.equal(model.filteredAttentionItems.length, 0);
    assert.equal(model.filteredPinnedEntries.length, 0);
    assert.deepEqual(
      model.projectRenderModels[0].unclassifiedConversations.map((c) => c.agent.agent_id),
      ["ag_primary"],
    );
  });
});
