import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  isAgentAsyncWorkRunning,
  isAgentBackgroundWaiting,
  isAgentForegroundRunning,
  isAgentSessionInFlight,
  isAgentTimerWaiting,
  isAgentTurnBusy,
  resolvePromptDispatchMode,
} from "./agent-status.ts";
import { isSidebarConversationUnread } from "../components/sidebar/sidebar-model.ts";
import type { AgentCardView, SidebarConversationView } from "./orbit-ipc.ts";

function makeCard(overrides: Partial<AgentCardView> = {}): AgentCardView {
  return {
    agent_id: "ag_1",
    workspace_id: "ws_1",
    cwd: "/repo",
    title: "Session",
    provider: "claude_code",
    provider_label: "Claude Code",
    model: null,
    effort: null,
    mode: "auto",
    status_label: "Idle",
    is_running: false,
    has_background_tasks: false,
    has_armed_timers: false,
    has_running_subagents: false,
    has_pending_async_work: false,
    is_awaiting_permission: false,
    parent_agent_id: null,
    attention: "none",
    latest_seq: 10,
    updated_at_rfc3339: "2026-12-03T00:00:00Z",
    is_pinned: false,
    seen_seq: 10,
    is_unread: false,
    ...overrides,
  };
}

function makeConv(agent: AgentCardView, isUnread = agent.is_unread): SidebarConversationView {
  return {
    host_id: "h1",
    agent,
    is_pinned: agent.is_pinned,
    is_unread: isUnread,
    is_worktree: false,
    seen_seq: agent.seen_seq,
  };
}

describe("agent-status & session settlement parity", () => {
  it("distinguishes timer-only waits from active background command tasks while keeping both directly talkable", () => {
    const timerCard = makeCard({
      status_label: "Waiting for 1 timer",
      is_running: false,
      has_background_tasks: false,
      has_armed_timers: true,
      has_pending_async_work: true,
    });
    assert.equal(isAgentForegroundRunning(timerCard), false);
    assert.equal(isAgentBackgroundWaiting(timerCard), false);
    assert.equal(isAgentTimerWaiting(timerCard), true);
    assert.equal(isAgentAsyncWorkRunning(timerCard), false);
    assert.equal(isAgentSessionInFlight(timerCard), true);
    assert.equal(isAgentTurnBusy(timerCard), false);
    assert.equal(resolvePromptDispatchMode(timerCard, true, false), "send_idle");

    const bgCmdCard = makeCard({
      status_label: "Waiting for 1 background task",
      is_running: false,
      has_background_tasks: true,
      has_armed_timers: false,
      has_pending_async_work: true,
    });
    assert.equal(isAgentForegroundRunning(bgCmdCard), false);
    assert.equal(isAgentBackgroundWaiting(bgCmdCard), true);
    assert.equal(isAgentTimerWaiting(bgCmdCard), false);
    assert.equal(isAgentAsyncWorkRunning(bgCmdCard), true);
    assert.equal(isAgentSessionInFlight(bgCmdCard), true);
    assert.equal(isAgentTurnBusy(bgCmdCard), false);
    assert.equal(resolvePromptDispatchMode(bgCmdCard, true, false), "send_idle");
  });

  it("keeps daemon handoff grace window and running subagents spinning without premature unread blue dot", () => {
    const graceCard = makeCard({
      status_label: "Idle",
      is_running: false,
      has_pending_async_work: true,
      attention: "finished",
      is_unread: true,
    });
    assert.equal(isAgentAsyncWorkRunning(graceCard), true);
    assert.equal(isAgentSessionInFlight(graceCard), true);
    assert.equal(
      isSidebarConversationUnread(makeConv(graceCard, true), {
        workspacePanel: "conversation",
        isDraftNewSession: false,
        selectedHostId: "h1",
        selectedAgentId: "other_ag",
      }),
      false,
    );

    const parentWithSubagent = makeCard({
      status_label: "Idle",
      is_running: false,
      has_running_subagents: true,
      has_pending_async_work: true,
      attention: "finished",
      is_unread: true,
    });
    assert.equal(isAgentAsyncWorkRunning(parentWithSubagent), true);
    assert.equal(
      isSidebarConversationUnread(makeConv(parentWithSubagent, true), {
        workspacePanel: "conversation",
        isDraftNewSession: false,
        selectedHostId: "h1",
        selectedAgentId: "other_ag",
      }),
      false,
    );
  });

  it("preserves explicit ManualUnread even when a thread is timer-waiting, and shows blue dot once genuinely settled", () => {
    const manualUnreadTimer = makeCard({
      status_label: "Waiting for 1 timer",
      has_armed_timers: true,
      has_pending_async_work: true,
      attention: "manual_unread",
      is_unread: true,
    });
    assert.equal(
      isSidebarConversationUnread(makeConv(manualUnreadTimer, true), {
        workspacePanel: "conversation",
        isDraftNewSession: false,
        selectedHostId: "h1",
        selectedAgentId: "other_ag",
      }),
      true,
    );

    const settled = makeCard({
      status_label: "Idle",
      has_pending_async_work: false,
      attention: "finished",
      is_unread: true,
    });
    assert.equal(isAgentSessionInFlight(settled), false);
    assert.equal(
      isSidebarConversationUnread(makeConv(settled, true), {
        workspacePanel: "conversation",
        isDraftNewSession: false,
        selectedHostId: "h1",
        selectedAgentId: "other_ag",
      }),
      true,
    );

    const erroredWithTimer = makeCard({
      status_label: "Error",
      has_armed_timers: true,
      has_pending_async_work: true,
      attention: "error",
      is_unread: true,
    });
    assert.equal(
      isSidebarConversationUnread(makeConv(erroredWithTimer, true), {
        workspacePanel: "conversation",
        isDraftNewSession: false,
        selectedHostId: "h1",
        selectedAgentId: "other_ag",
      }),
      true,
    );
  });

  it("handles legacy older daemons without has_background_tasks/has_armed_timers/status_label safely", () => {
    const legacyTimer = {
      is_running: true,
      status_label: "Waiting for 1 timer",
    } as AgentCardView;
    assert.equal(isAgentForegroundRunning(legacyTimer), false);
    assert.equal(isAgentBackgroundWaiting(legacyTimer), false);
    assert.equal(isAgentTimerWaiting(legacyTimer), true);

    const partialMock = { is_running: false } as unknown as AgentCardView;
    assert.equal(isAgentSessionInFlight(partialMock), false);
    assert.equal(isAgentAsyncWorkRunning(partialMock), false);
  });

  it("handles structured waiting_on accurately including simultaneous timer + background task", () => {
    const timerAndBg = makeCard({
      status_label: "Waiting for 1 background task, 1 timer",
      is_running: false,
      has_armed_timers: true,
      has_background_tasks: true,
      has_pending_async_work: true,
      waiting_on: { timers: 1, subagents: 0, background_tasks: 1, goals: 0 },
    });
    assert.equal(isAgentTimerWaiting(timerAndBg), true);
    assert.equal(isAgentBackgroundWaiting(timerAndBg), true);
    assert.equal(
      isAgentAsyncWorkRunning(timerAndBg),
      true,
      "simultaneous timer + background task must keep async work running",
    );

    const timerOnlyStructured = makeCard({
      status_label: "Waiting for 2 timers",
      is_running: false,
      has_armed_timers: true,
      has_background_tasks: false,
      has_pending_async_work: true,
      waiting_on: { timers: 2, subagents: 0, background_tasks: 0, goals: 0 },
    });
    assert.equal(isAgentTimerWaiting(timerOnlyStructured), true);
    assert.equal(isAgentAsyncWorkRunning(timerOnlyStructured), false);

    // Running foreground turn + concurrent open background task MUST stay foreground-running
    // and route prompt dispatch to enqueue/steer (NEVER `send_idle`).
    const runningWithConcurrentBg = makeCard({
      status_label: "Running",
      is_running: true,
      is_foreground_running: true,
      has_background_tasks: false,
      has_pending_async_work: true,
      waiting_on: { timers: 0, subagents: 0, background_tasks: 1, goals: 0 },
    });
    assert.equal(isAgentForegroundRunning(runningWithConcurrentBg), true);
    assert.equal(isAgentBackgroundWaiting(runningWithConcurrentBg), false);
    assert.equal(resolvePromptDispatchMode(runningWithConcurrentBg, true, false), "enqueue_server");
    assert.equal(resolvePromptDispatchMode(runningWithConcurrentBg, true, true), "steer");
  });
});
