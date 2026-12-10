import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { AgentCardView, HostDetailView, SidebarConversationView } from "./orbit-ipc.ts";
import {
  conflictFilePathKey,
  createHorizontalSwipeTrackerState,
  evaluateTitlebarHorizontalSwipe,
  getActiveWorkspaceConflicts,
  normalizeConflictFilePath,
  resolveAdjacentWorkspaceMember,
  resolveEffectiveSessionTitle,
  resolveNextWorkspaceMemberAfterArchive,
  resolveSessionSecondaryLine,
  resolveSessionSignal,
  resolveWorkspaceDirectoryModel,
  resolveWorkspaceEntryAgentId,
} from "./workspace-navigation.ts";

function makeAgent(id: string, title: string, overrides: Partial<AgentCardView> = {}): AgentCardView {
  return {
    agent_id: id,
    host_id: "h1",
    workspace_id: "ws_1",
    title,
    cwd: "/repo/orbit",
    provider: "claude_code",
    is_running: false,
    is_awaiting_permission: false,
    updated_at_rfc3339: "2026-12-07T12:00:00Z",
    created_at_rfc3339: "2026-12-07T10:00:00Z",
    last_human_prompt_at_rfc3339: "2026-12-07T11:00:00Z",
    status_label: "Idle",
    ...overrides,
  } as unknown as AgentCardView;
}

describe("workspace-navigation shared primitives", () => {
  it("resolves canonical signal priority consistently (awaiting > error > manual_unread > running > timer > unread > worktree > idle)", () => {
    const awaiting = makeAgent("a1", "A", { is_awaiting_permission: true, is_running: true, status_label: "Error" });
    assert.equal(resolveSessionSignal({ agent: awaiting, isUnread: true, isWorktree: true }), "awaiting_permission");

    const errored = makeAgent("a2", "B", { status_label: "Error", is_running: true });
    assert.equal(resolveSessionSignal({ agent: errored, isUnread: true }), "error");

    const manualUnread = makeAgent("a3", "C", { attention: "manual_unread", is_running: true });
    assert.equal(resolveSessionSignal({ agent: manualUnread, isUnread: true }), "manual_unread");

    const running = makeAgent("a4", "D", { is_running: true, has_armed_timers: true });
    assert.equal(resolveSessionSignal({ agent: running, isUnread: true }), "running");

    const timerPlusBg = makeAgent("a4b", "D2", { has_armed_timers: true, has_background_tasks: true });
    assert.equal(resolveSessionSignal({ agent: timerPlusBg, isUnread: true }), "running");

    const timerOnly = makeAgent("a5", "E", { has_armed_timers: true, has_background_tasks: false });
    assert.equal(resolveSessionSignal({ agent: timerOnly, isUnread: true }), "timer");

    const unread = makeAgent("a6", "F");
    assert.equal(resolveSessionSignal({ agent: unread, isUnread: true }), "unread");

    const wt = makeAgent("a7", "G", { worktree_branch: "feat/nav" });
    assert.equal(resolveSessionSignal({ agent: wt }), "worktree");

    const idle = makeAgent("a8", "H");
    assert.equal(resolveSessionSignal({ agent: idle }), "idle");
  });

  it("derives readable 2nd-line context without repeating the title", () => {
    const waiting = makeAgent("a1", "Fix reconnect", { is_awaiting_permission: true });
    assert.deepEqual(
      resolveSessionSecondaryLine({
        agent: waiting,
        effectiveTitle: "Fix reconnect",
        signal: "awaiting_permission",
        pendingPermissionTitle: "Run cargo test",
        waitingApprovalLabel: "Waiting for approval",
        runningFallbackLabel: "Working…",
        errorFallbackLabel: "Error",
        timerFallbackLabel: "Timer armed",
      }),
      { text: "Waiting for approval: Run cargo test", tone: "warning" },
    );

    const summarized = makeAgent("a2", "Fix reconnect", {
      task_summary: "Updated backoff jitter and offline queue replay",
    });
    assert.deepEqual(
      resolveSessionSecondaryLine({
        agent: summarized,
        effectiveTitle: "Fix reconnect",
        signal: "idle",
        waitingApprovalLabel: "Waiting for approval",
        runningFallbackLabel: "Working…",
        errorFallbackLabel: "Error",
        timerFallbackLabel: "Timer armed",
      }),
      { text: "Updated backoff jitter and offline queue replay", tone: "default" },
    );

    // Identical task_summary falls back to worktree branch instead of duplicating line 1
    const dupSummary = makeAgent("a3", "Fix reconnect", {
      task_summary: "Fix reconnect",
      worktree_branch: "fix/reconnect",
    });
    assert.deepEqual(
      resolveSessionSecondaryLine({
        agent: dupSummary,
        effectiveTitle: "Fix reconnect",
        signal: "idle",
        waitingApprovalLabel: "Waiting for approval",
        runningFallbackLabel: "Working…",
        errorFallbackLabel: "Error",
        timerFallbackLabel: "Timer armed",
      }),
      { text: "fix/reconnect", tone: "default" },
    );
  });

  it("keeps full undeduplicated workspace members in canonical order and supports manual scope order", () => {
    const a1 = makeAgent("a1", "Older task", { last_human_prompt_at_rfc3339: "2026-12-07T09:00:00Z" });
    const a2 = makeAgent("a2", "Newest task", {
      last_human_prompt_at_rfc3339: "2026-12-07T12:00:00Z",
      is_awaiting_permission: true,
    });
    const a3 = makeAgent("a3", "Middle task", {
      last_human_prompt_at_rfc3339: "2026-12-07T11:00:00Z",
      is_running: true,
    });
    const child = makeAgent("c1", "Internal subagent", { parent_agent_id: "a2" });

    const hostDetail = {
      workspaces: [{ workspace_id: "ws_1", title: "Nav Redesign", is_curated: true, board_revision: 3 }],
      agents: [a1, a2, a3, child],
      pending_permissions: [{ agent_id: "a2", title: "Edit top-bar.tsx" }],
      workspace_events: {},
      workspace_boards: {},
    } as unknown as HostDetailView;

    const sidebarConvs = [
      { host_id: "h1", agent: a1, is_worktree: false, is_pinned: true, is_unread: true, seen_seq: 0 },
    ] as unknown as SidebarConversationView[];

    const recentModel = resolveWorkspaceDirectoryModel({
      hostId: "h1",
      workspaceId: "ws_1",
      hostDetail,
      sidebarConversations: sidebarConvs,
      archivedThreads: {},
      threadCustomTitles: { "h1::a1": "Custom renamed task" },
      sidebarProjectSort: "recent",
      threadManualOrder: {},
      runningParentThreadKeys: new Set(),
      workspacePanel: "conversation",
      isDraftNewSession: false,
      selectedHostId: "h1",
      selectedAgentId: "a3",
    });

    assert.deepEqual(
      recentModel.members.map((m) => m.agent.agent_id),
      ["a2", "a3", "a1"],
    );
    assert.equal(recentModel.totalCount, 3);
    assert.equal(recentModel.activeIndex, 1);
    assert.equal(recentModel.awaitingCount, 1);
    assert.equal(recentModel.runningCount, 1);
    assert.equal(recentModel.unreadCount, 1);
    assert.equal(recentModel.topSignal, "awaiting_permission");
    assert.equal(recentModel.members[0].pendingPermissionTitle, "Edit top-bar.tsx");
    assert.equal(recentModel.members[2].effectiveTitle, "Custom renamed task");
    assert.equal(recentModel.members[2].isCustomTitle, true);

    // Adjacent stepping clamps cleanly without wrapping
    assert.equal(resolveAdjacentWorkspaceMember(recentModel.members, "a3", -1)?.agent.agent_id, "a2");
    assert.equal(resolveAdjacentWorkspaceMember(recentModel.members, "a3", 1)?.agent.agent_id, "a1");
    assert.equal(resolveAdjacentWorkspaceMember(recentModel.members, "a2", -1), null);
    assert.equal(resolveAdjacentWorkspaceMember(recentModel.members, "a1", 1), null);

    // Manual order overrides recent order identically to sidebar
    const manualModel = resolveWorkspaceDirectoryModel({
      hostId: "h1",
      workspaceId: "ws_1",
      hostDetail,
      archivedThreads: {},
      threadCustomTitles: {},
      sidebarProjectSort: "manual",
      threadManualOrder: { "ws:h1::ws_1": ["a1", "a2", "a3"] },
      runningParentThreadKeys: new Set(),
      workspacePanel: "conversation",
      isDraftNewSession: false,
      selectedHostId: "h1",
      selectedAgentId: "a1",
    });
    assert.deepEqual(
      manualModel.members.map((m) => m.agent.agent_id),
      ["a1", "a2", "a3"],
    );

    // Entry target restores last visited valid member or falls back to first member
    assert.equal(resolveWorkspaceEntryAgentId(manualModel.members, "a3"), "a3");
    assert.equal(resolveWorkspaceEntryAgentId(manualModel.members, "deleted_id"), "a1");
    assert.equal(resolveWorkspaceEntryAgentId([], "a3"), null);
  });

  it("classifies horizontal titlebar swipes with 2x dominance and single commit per inertial gesture", () => {
    let state = createHorizontalSwipeTrackerState();

    // Vertical scroll is never hijacked
    const vertical = evaluateTitlebarHorizontalSwipe(state, { deltaX: 12, deltaY: 30, nowMs: 100 });
    assert.equal(vertical.consumed, false);
    assert.equal(vertical.step, 0);
    state = vertical.nextState;

    // Fresh horizontal gesture builds preview, then commits once past 48px
    const p1 = evaluateTitlebarHorizontalSwipe(state, { deltaX: 28, deltaY: 2, nowMs: 500 });
    assert.equal(p1.consumed, true);
    assert.equal(p1.step, 0);
    assert.equal(p1.previewDirection, 1);
    state = p1.nextState;

    const commit = evaluateTitlebarHorizontalSwipe(state, { deltaX: 24, deltaY: 3, nowMs: 520 });
    assert.equal(commit.consumed, true);
    assert.equal(commit.step, 1);
    assert.equal(commit.nextState.lockedUntilIdle, true);
    state = commit.nextState;

    // Inertial tail stays locked and never double-flips
    const tail = evaluateTitlebarHorizontalSwipe(state, { deltaX: 80, deltaY: 0, nowMs: 560 });
    assert.equal(tail.step, 0);
    state = tail.nextState;

    // After idle pause >= 260ms, next swipe is accepted cleanly (Shift+Wheel maps deltaY)
    const nextGesture = evaluateTitlebarHorizontalSwipe(state, {
      deltaX: 0,
      deltaY: -60,
      shiftKey: true,
      nowMs: 900,
    });
    assert.equal(nextGesture.step, -1);
    assert.equal(nextGesture.consumed, true);
  });

  it("preserves full readable titles without hard 17-char truncation", () => {
    const longChinese = "解决多工作区和多会话下的侧边栏平铺过载与顶栏堆叠问题";
    assert.equal(resolveEffectiveSessionTitle(makeAgent("a1", longChinese)), longChinese);
  });

  it("picks Chrome-style adjacent workspace sibling after archiving an active tab", () => {
    const members = [
      { agent: makeAgent("a1", "One") },
      { agent: makeAgent("a2", "Two") },
      { agent: makeAgent("a3", "Three") },
    ];
    // Closing first/middle tab focuses the sibling to its right
    assert.equal(resolveNextWorkspaceMemberAfterArchive(members, "a1")?.agent.agent_id, "a2");
    assert.equal(resolveNextWorkspaceMemberAfterArchive(members, "a2")?.agent.agent_id, "a3");
    // Closing the rightmost tab falls back to the sibling on its left
    assert.equal(resolveNextWorkspaceMemberAfterArchive(members, "a3")?.agent.agent_id, "a2");
    // Closing the sole remaining tab returns null
    assert.equal(resolveNextWorkspaceMemberAfterArchive([members[0]], "a1"), null);
  });

  it("computes active conflicts with per-file resolution, global resolution, idle decay, and Windows paths", () => {
    assert.equal(normalizeConflictFilePath("\\\\?\\C:\\Repo\\src\\lib.rs"), "C:/Repo/src/lib.rs");
    assert.equal(normalizeConflictFilePath("\\\\?\\UNC\\server\\share\\repo\\"), "//server/share/repo");
    assert.equal(conflictFilePathKey(".\\src\\main.rs"), "src/main.rs");
    assert.equal(conflictFilePathKey("\\\\?\\C:\\Repo\\SRC\\Main.rs"), "c:/repo/src/main.rs");

    const nowMs = Date.parse("2026-12-10T10:15:00Z");
    const t0 = "2026-12-10T10:00:00Z";
    const tOld = "2026-12-10T09:00:00Z";

    const events = [
      { seq: 1, workspace_id: "ws_1", kind: "conflict_warning" as const, summary: "A", file_path: "src\\a.rs", created_at: t0 },
      { seq: 2, workspace_id: "ws_1", kind: "conflict_warning" as const, summary: "B", file_path: "src/b.rs", created_at: t0 },
      { seq: 3, workspace_id: "ws_1", kind: "conflict_resolved" as const, summary: "Resolved A", file_path: "./src/a.rs", created_at: t0 },
    ];
    assert.deepEqual(
      getActiveWorkspaceConflicts(events, { nowMs, allPeersIdle: false }).map((e) => e.seq),
      [2],
    );

    const rewarn = [
      ...events,
      { seq: 4, workspace_id: "ws_1", kind: "conflict_warning" as const, summary: "A2", file_path: "src/a.rs", created_at: t0 },
    ];
    assert.deepEqual(
      getActiveWorkspaceConflicts(rewarn, { nowMs, allPeersIdle: false }).map((e) => e.seq),
      [4, 2],
    );

    const globalClear = [
      { seq: 5, workspace_id: "ws_1", kind: "conflict_resolved" as const, summary: "All clear", file_path: null, created_at: t0 },
      { seq: 2, workspace_id: "ws_1", kind: "conflict_warning" as const, summary: "B", file_path: "src/b.rs", created_at: t0 },
    ];
    assert.deepEqual(getActiveWorkspaceConflicts(globalClear, { nowMs, allPeersIdle: false }), []);

    const stale = [
      { seq: 1, workspace_id: "ws_1", kind: "conflict_warning" as const, summary: "Old", file_path: "src/old.rs", created_at: tOld },
    ];
    assert.equal(getActiveWorkspaceConflicts(stale, { nowMs, allPeersIdle: false }).length, 1);
    assert.equal(getActiveWorkspaceConflicts(stale, { nowMs, allPeersIdle: true }).length, 0);
  });
});
