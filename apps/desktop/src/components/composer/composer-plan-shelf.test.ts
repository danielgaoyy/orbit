import assert from "node:assert/strict";
import { it } from "node:test";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";
import type { SessionPlanStepView, TimelineItemView } from "../../lib/orbit-ipc.ts";
import { summarizeWorkChunk } from "../../lib/turn-delegation-split.ts";
import {
  type PlanActivityMode,
  createPlanShelfCache,
  describePlan,
  planSourceTurn,
  reconcilePlanShelf,
  resolvePlanActivityMode,
  traceStatus,
} from "./composer-plan-shelf-model.ts";

function step(id: string, status: SessionPlanStepView["status"], seq = 2): SessionPlanStepView {
  return { id, title: `Step ${id}`, active_form: `Working on ${id}`, status, updated_seq: seq };
}

function update(
  steps: SessionPlanStepView[],
  running = false,
  previous: ReturnType<typeof reconcilePlanShelf> = null,
  turn: number | null = 1,
  latestTurnAnchorSeq: number | null = null,
) {
  const next = reconcilePlanShelf(
    previous,
    describePlan(steps, running, latestTurnAnchorSeq),
    turn,
  );
  assert.ok(next);
  return next;
}

it("removes the shelf and its preference on an empty projection", () => {
  const previous = update([step("a", "pending")]);
  assert.equal(describePlan([], true), null);
  assert.equal(reconcilePlanShelf(previous, describePlan([], false), 1), null);
});

it("renders no empty wrapper, hides stale settled plans on fresh mount, and renders refined ring header", async () => {
  const server = await createServer({
    server: { middlewareMode: true, hmr: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
  try {
    const { ComposerPlanShelf } = await server.ssrLoadModule(
      "/src/components/composer/composer-plan-shelf.tsx",
    );
    const render = (
      planSteps: SessionPlanStepView[],
      hasPendingDecisions: boolean,
      activityMode: PlanActivityMode | boolean,
      agentId = "session",
      latestTurnAnchorSeq: number | null = 1,
    ) =>
      renderToStaticMarkup(
        createElement(ComposerPlanShelf, {
          hostId: "host",
          agentId,
          sourceTurn: 1,
          latestTurnAnchorSeq,
          planSteps,
          hasPendingDecisions,
          ...(typeof activityMode === "boolean"
            ? { isForegroundRunning: activityMode }
            : { activityMode }),
        }),
      );
    assert.equal(render([], true, false), "");
    const active = [step("a", "in_progress"), step("b", "completed")];
    const openHtml = render(active, false, true, "active-open");
    assert.match(openHtml, /<button\b[^>]*aria-expanded="true"/);
    assert.match(openHtml, /aria-valuenow="1"/);
    // Expanded header stays clean and does not duplicate the active step title above the list.
    assert.equal((openHtml.match(/Working on a/g) ?? []).length, 1);

    const yielding = render(active, true, true, "active-yielding");
    assert.match(yielding, /<button\b[^>]*aria-expanded="false"/);
    assert.match(yielding, /aria-disabled="true"/);
    assert.equal(yielding.match(/<button\b/g)?.length, 1);

    // Stopped or failed plan on the current turn can be dismissed cleanly instead of staying pinned.
    const stoppedCurrentTurn = render(active, false, false, "stopped-current", 1);
    assert.match(stoppedCurrentTurn, /aria-label="Dismiss finished plan"/);
    assert.match(stoppedCurrentTurn, /paused/i);
    const failedCurrentTurn = render([step("a", "failed", 2)], false, false, "failed-current", 1);
    assert.match(failedCurrentTurn, /aria-label="Dismiss finished plan"/);
    assert.match(failedCurrentTurn, /failed/i);

    // Already-settled historical plan on fresh mount stays hidden so old tasks never haunt the composer.
    const settled = [step("a", "skipped")];
    assert.equal(render(settled, false, false, "historical-settled"), "");
    // While still running in the foreground, a newly completed plan collapses immediately to a
    // single-line completed pill and exposes its manual dismiss button without hiding on a timer.
    const liveSettled = render(settled, false, true, "live-settled");
    assert.match(liveSettled, /<button\b[^>]*aria-expanded="false"/);
    assert.match(liveSettled, /aria-valuenow="1"/);
    assert.match(liveSettled, /aria-label="Dismiss finished plan"/);

    // Incomplete plan from an earlier turn stays visible without a false "(paused)" tag
    // while a continuation turn is actively running, and shows "(paused)" when stopped.
    const staleRunningContinuation = render(
      [step("a", "in_progress", 2)],
      false,
      true,
      "stale-prev-run",
      10,
    );
    assert.match(staleRunningContinuation, /aria-label="Dismiss finished plan"/);
    assert.doesNotMatch(staleRunningContinuation, /paused/i);

    const staleStopped = render([step("a", "in_progress", 2)], false, false, "stale-prev-stop", 10);
    assert.match(staleStopped, /aria-label="Dismiss finished plan"/);
    assert.match(staleStopped, /paused/i);

    // Background-active work (running subagents / background tasks / timers / active goal)
    // keeps in_progress steps visibly running without "(paused)" or a premature dismiss button.
    const backgroundActiveHtml = render(active, false, "background_active", "bg-active", 1);
    assert.match(backgroundActiveHtml, /Working on a/);
    assert.doesNotMatch(backgroundActiveHtml, /paused/i);
    assert.doesNotMatch(backgroundActiveHtml, /aria-label="Dismiss finished plan"/);

    // Pending permission/question/plan approval shows neutral "awaiting input" instead of "(paused)".
    const awaitingDecisionHtml = render(active, true, "awaiting_decision", "awaiting-dec", 1);
    assert.match(awaitingDecisionHtml, /awaiting input/i);
    assert.doesNotMatch(awaitingDecisionHtml, /paused/i);
    assert.doesNotMatch(awaitingDecisionHtml, /aria-label="Dismiss finished plan"/);
  } finally {
    await server.close();
  }
});

it("reconciles all five wire statuses and counts completed plus skipped", () => {
  const steps = [
    step("a", "pending"),
    step("b", "in_progress"),
    step("c", "completed"),
    step("d", "skipped"),
    step("e", "failed"),
  ];
  const plan = describePlan(steps, true);
  assert.ok(plan);
  assert.deepEqual(
    plan.rows.map((row) => [row.title, traceStatus[row.state]]),
    [
      ["Step a", "pending"],
      ["Working on b", "running"],
      ["Step c", undefined],
      ["Step d", undefined],
      ["Step e", "error"],
    ],
  );
  assert.equal(plan.headline?.id, "b");
  assert.equal(plan.done, 2);
  assert.equal(plan.skipped, 1);
  assert.equal(plan.hasFailure, true);
  assert.equal(plan.canDismiss, false);
  assert.equal(describePlan([steps[4]], false)?.allSettled, false);
});

it("keeps stale progress static when idle or when belonging to a previous turn", () => {
  const rows = [step("next", "pending", 4), step("current", "in_progress", 4)];
  const paused = describePlan(rows, false)?.headline;
  assert.equal(paused?.state, "paused");
  assert.equal(paused.title, "Step current");
  assert.equal(traceStatus[paused.state], "pending");
  // When a newer turn (anchor_seq 10) is actively running, turn 1's carried-over in_progress
  // steps neither spin as live `running` nor display misleading `paused`; they present as
  // neutral `pending` while remaining the headline and dismissible until the new turn updates the plan.
  const prevTurnRunning = describePlan(rows, true, 10);
  assert.equal(prevTurnRunning?.isFromPreviousTurn, true);
  assert.equal(prevTurnRunning?.headline?.id, "current");
  assert.equal(prevTurnRunning?.headline?.state, "pending");
  assert.equal(prevTurnRunning?.canDismiss, true);
  assert.equal(describePlan([...rows, step("error", "failed")], false)?.headline?.state, "failed");
  assert.equal(
    describePlan([{ ...rows[1], active_form: "" }], true)?.headline?.title,
    "Step current",
  );
  assert.equal(rows[1].status, "in_progress");
});

it("preserves manual collapse across same-turn progress, idle transitions and snapshot replays", () => {
  const rows = [step("a", "pending"), step("b", "pending")];
  const initial = update(rows, true);
  assert.equal(initial.open, true);
  const collapsed = { ...initial, open: false };
  const progress = [step("a", "completed", 4), step("b", "in_progress", 4)];
  const active = update(progress, true, collapsed);
  assert.equal(active.open, false);
  assert.strictEqual(
    update(
      progress.map((row) => ({ ...row })),
      false,
      active,
    ),
    active,
  );
  assert.equal(update([step("x", "pending", 7)], false, active).open, true);
});

it("resets disclosure for a new turn's snapshot even if explicit IDs and titles repeat", () => {
  const previous = { ...update([step("a", "in_progress")]), open: false };
  assert.equal(update([step("a", "pending", 11)], true, previous, 10).open, true);
});

it("finds the plan's source turn across new prompts, history gaps and incremental TaskUpdate", () => {
  const updateItem: TimelineItemView = {
    item_type: "tool_call",
    seq: 12,
    call_id: "u",
    status: "completed",
    summary_title: "Updated plan",
    detail: { kind: "generic", tool_name: "mcp__tasks__TaskUpdate", arguments_json: "{}" },
    diff_files: [],
  };
  const turns = [
    { anchor_seq: 3, live_segments: [] },
    {
      anchor_seq: 10,
      live_segments: [
        {
          kind: "step_group" as const,
          key: "u",
          first_seq: 12,
          items: [updateItem],
          summary: summarizeWorkChunk([updateItem]),
          has_following_content: false,
          has_running_step: false,
        },
      ],
    },
  ];
  assert.equal(planSourceTurn(turns, 2), null);
  assert.equal(planSourceTurn(turns, 7), 3);
  assert.equal(planSourceTurn(turns, 10), 10);
  const collapsed = { ...update([step("a", "pending", 7)], true, null, 3), open: false };
  const source = planSourceTurn(turns, 12);
  assert.equal(source, null);
  assert.equal(update([step("a", "in_progress", 12)], true, collapsed, source).open, false);
});

it("collapses immediately upon settling (even during foreground), stays visible across idle without timers, and retires on next turn", () => {
  // Fresh mount on an already-completed historical plan starts hidden immediately.
  const staleMount = update([step("a", "completed", 5)], false, null, 1, 1);
  assert.equal(staleMount.dismissed, true);

  // Live transition: active -> completed/skipped while still streaming foreground summary
  // collapses immediately to a single line and stays visible (never auto-dismisses on a timer).
  const active = update([step("a", "in_progress"), step("b", "pending")], true, null, 1, 1);
  const done = [step("a", "completed", 5), step("b", "skipped", 5)];
  assert.equal(describePlan(done, true, 1)?.canDismiss, true);
  const stillRunning = update(done, true, active, 1, 1);
  assert.equal(stillRunning.open, false);
  assert.equal(stillRunning.autoCollapsed, true);
  assert.equal(stillRunning.dismissed, false);

  // Settling into idle preserves the quiet single-line completed pill.
  const idle = update(done, false, stillRunning, 1, 1);
  assert.equal(idle.open, false);
  assert.equal(idle.autoCollapsed, true);
  assert.equal(idle.dismissed, false);
  assert.equal(describePlan(done, false, 1)?.canDismiss, true);

  // Manual expand -> collapse keeps it visible (collapsing never deletes the shelf).
  const reopened = { ...idle, open: true };
  assert.strictEqual(update(done, false, reopened, 1, 1), reopened);
  const recollapsed = { ...reopened, open: false };
  assert.strictEqual(update(done, false, recollapsed, 1, 1), recollapsed);
  assert.equal(recollapsed.dismissed, false);

  // Reopening an existing step after settling re-expands cleanly.
  const reopenedStep = [step("a", "completed", 5), step("b", "in_progress", 6)];
  const reExpanded = update(reopenedStep, true, recollapsed, 1, 1);
  assert.equal(reExpanded.open, true);
  assert.equal(reExpanded.autoCollapsed, false);

  // Starting a brand-new turn (anchor_seq 10) retires the completed plan immediately.
  const nextTurn = update(done, true, recollapsed, 1, 10);
  assert.equal(nextTurn.dismissed, true);
});

it("reappears cleanly when a new todo list arrives after dismissal or completion", () => {
  const active = update([step("a", "in_progress", 2)], true, null, 1, 1);
  const done = [step("a", "completed", 5)];
  const settled = update(done, false, active, 1, 1);
  const dismissed = { ...settled, dismissed: true };

  // Replaying identical settled plan stays hidden.
  assert.equal(update(done, false, dismissed, 1, 1).dismissed, true);

  // New plan in a later turn reappears even if step IDs/titles repeat.
  const nextTurnSameTitles = update([step("a", "in_progress", 12)], true, dismissed, 10, 10);
  assert.equal(nextTurnSameTitles.dismissed, false);
  assert.equal(nextTurnSameTitles.open, true);

  // New plan with new steps reappears and expands immediately.
  const brandNew = update([step("x", "pending", 8), step("y", "in_progress", 8)], true, dismissed, 1, 1);
  assert.equal(brandNew.dismissed, false);
  assert.equal(brandNew.open, true);

  // Dismissing a stopped or failed plan on the current turn persists until resumed or updated.
  const stoppedCurrent = update([step("a", "in_progress", 2), step("b", "failed", 2)], false, null, 1, 1);
  const dismissedStopped = { ...stoppedCurrent, dismissed: true };
  assert.equal(
    update([step("a", "in_progress", 2), step("b", "failed", 2)], false, dismissedStopped, 1, 1).dismissed,
    true,
  );
  // Resuming foreground execution on the same turn makes the active plan reappear.
  assert.equal(
    update([step("a", "in_progress", 2), step("b", "failed", 2)], true, dismissedStopped, 1, 1).dismissed,
    false,
  );

  // Dismissing an abandoned previous-turn incomplete plan stays dismissed until updated.
  const abandoned = update([step("a", "in_progress", 2)], false, null, 1, 10);
  const dismissedAbandoned = { ...abandoned, dismissed: true };
  assert.equal(update([step("a", "in_progress", 2)], false, dismissedAbandoned, 1, 10).dismissed, true);
  assert.equal(update([step("a", "in_progress", 14)], true, dismissedAbandoned, 10, 10).dismissed, false);
});

it("never flickers or resurrects a settled plan across optimistic send (anchor_seq 0) and HostChanged/TimelineChanged ordering", () => {
  // 1. Plan completes live in Turn 1 (anchor_seq = 10) while still streaming -> collapses immediately
  //    to a dismissible single line and stays visible when foreground becomes idle.
  const active = update([step("a", "in_progress", 20)], true, null, 10, 10);
  const done = [step("a", "completed", 50)];
  const settledWhileStreaming = update(done, true, active, 10, 10);
  assert.equal(settledWhileStreaming.open, false);
  assert.equal(settledWhileStreaming.autoCollapsed, true);
  assert.equal(settledWhileStreaming.dismissed, false);
  const settled = update(done, false, settledWhileStreaming, 10, 10);
  assert.equal(settled.open, false);
  assert.equal(settled.dismissed, false);

  // Brief foreground status blip (false -> true -> false) keeps the collapsed completed pill stable.
  const blipRunning = update(done, true, settled, 10, 10);
  assert.equal(blipRunning.open, false);
  assert.equal(blipRunning.dismissed, false);
  const blipIdle = update(done, false, blipRunning, 10, 10);
  assert.equal(blipIdle.open, false);
  assert.equal(blipIdle.dismissed, false);

  // User manually clicks dismiss (×).
  const dismissed = { ...blipIdle, dismissed: true };

  // 2a. User sends next message: HostChanged flips running=true BEFORE TimelineChanged adds Turn 2.
  const afterHostChanged = update(done, true, dismissed, 10, 10);
  assert.equal(afterHostChanged.dismissed, true);

  // 2b. TimelineChanged appends optimistic Turn 2 with anchor_seq = 0.
  const turnsWithOptimistic = [
    { anchor_seq: 10, live_segments: [] },
    { anchor_seq: 0, live_segments: [] },
  ];
  assert.equal(planSourceTurn(turnsWithOptimistic, 50), 10);
  assert.equal(describePlan(done, true, 0)?.isFromPreviousTurn, true);
  const afterOptimisticTurn = update(done, true, afterHostChanged, 10, 0);
  assert.equal(afterOptimisticTurn.dismissed, true);

  // 2c. Daemon ACKs Turn 2 with real anchor_seq = 55: stays cleanly dismissed.
  const afterAckTurn = update(done, true, afterOptimisticTurn, 10, 55);
  assert.equal(afterAckTurn.dismissed, true);

  // 3. Even if the user sends a follow-up while the completed pill is still visible, optimistic Turn 2
  //    retires the completed plan immediately on anchor_seq = 0 (no hide -> show -> hide flicker).
  const retiredOnOptimistic = update(done, true, settled, 10, 0);
  assert.equal(retiredOnOptimistic.dismissed, true);
  assert.equal(update(done, true, retiredOnOptimistic, 10, 55).dismissed, true);

  // 4. Incomplete plan from Turn 1 also classifies as previous-turn immediately on anchor_seq = 0.
  const prevIncompleteOnOptimistic = describePlan([step("a", "in_progress", 20)], true, 0);
  assert.equal(prevIncompleteOnOptimistic?.isFromPreviousTurn, true);
  assert.equal(prevIncompleteOnOptimistic?.headline?.state, "pending");
  assert.equal(prevIncompleteOnOptimistic?.canDismiss, true);
});

it("keeps host and thread preferences separate when revisiting and bounds the session cache", () => {
  const cache = createPlanShelfCache(2);
  const a = JSON.stringify(["host1", "agent"]);
  const b = JSON.stringify(["host2", "agent"]);
  const c = JSON.stringify(["host1", "other"]);
  const dismissed = { ...update([step("a", "skipped")]), dismissed: true };
  const visible = update([step("a", "pending")]);
  cache.save(a, dismissed);
  cache.save(b, visible);
  assert.strictEqual(cache.get(a), dismissed);
  assert.strictEqual(cache.get(b), visible);
  cache.save(a, dismissed);
  cache.save(c, visible);
  assert.equal(cache.get(b), null);
  assert.strictEqual(cache.get(a), dismissed);
  cache.save(a, null);
  assert.equal(cache.get(a), null);
});

it("resolves all four plan activity modes and only marks paused when genuinely stopped", () => {
  assert.equal(
    resolvePlanActivityMode({ isForegroundRunning: true, hasPendingDecisions: true }),
    "foreground",
  );
  assert.equal(
    resolvePlanActivityMode({ isForegroundRunning: false, hasPendingDecisions: true }),
    "awaiting_decision",
  );
  assert.equal(
    resolvePlanActivityMode({ isForegroundRunning: false, isAwaitingPermission: true }),
    "awaiting_decision",
  );
  for (const bgSignal of [
    { hasBackgroundTasks: true },
    { hasRunningSubagents: true },
    { activeSubagentsCount: 1 },
    { runningBackgroundTasksCount: 2 },
    { hasActiveGoal: true },
  ]) {
    assert.equal(
      resolvePlanActivityMode({ isForegroundRunning: false, ...bgSignal }),
      "background_active",
    );
  }
  for (const timerSignal of [{ hasArmedTimers: true }, { armedTimersCount: 1 }]) {
    assert.equal(
      resolvePlanActivityMode({
        isForegroundRunning: false,
        activeSubagentsCount: 0,
        runningBackgroundTasksCount: 0,
        ...timerSignal,
      }),
      "timer_waiting",
    );
  }
  assert.equal(
    resolvePlanActivityMode({
      isForegroundRunning: false,
      hasPendingDecisions: false,
      isAwaitingPermission: false,
      hasBackgroundTasks: false,
      hasRunningSubagents: false,
      hasArmedTimers: false,
      activeSubagentsCount: 0,
      runningBackgroundTasksCount: 0,
      armedTimersCount: 0,
      hasActiveGoal: false,
    }),
    "stopped",
  );

  const steps = [step("a", "completed", 2), step("b", "in_progress", 2), step("c", "pending", 2)];

  // 1. Background-active (AutonomousWakeup / running subagents / background tasks / active goal)
  const bgPlan = describePlan(steps, "background_active", 1);
  assert.equal(bgPlan?.rows[1]?.state, "running");
  assert.equal(bgPlan?.rows[1]?.title, "Working on b");
  assert.equal(bgPlan?.headline?.state, "running");
  assert.equal(bgPlan?.canDismiss, false);

  // 1b. Pure timer_waiting keeps in_progress calm (pending, NOT spinning as "running" or paused)
  const timerPlan = describePlan(steps, "timer_waiting", 1);
  assert.equal(timerPlan?.rows[1]?.state, "pending");
  assert.equal(timerPlan?.rows[1]?.title, "Step b");
  assert.equal(timerPlan?.headline?.state, "pending");
  assert.equal(timerPlan?.canDismiss, false);

  // 2. Awaiting decision (permission/question/plan approval)
  const awaitingPlan = describePlan(steps, "awaiting_decision", 1);
  assert.equal(awaitingPlan?.rows[1]?.state, "waiting");
  assert.equal(awaitingPlan?.rows[1]?.title, "Step b");
  assert.equal(awaitingPlan?.headline?.state, "waiting");
  assert.equal(traceStatus.waiting, "pending");
  assert.equal(awaitingPlan?.canDismiss, false);

  // 3. Previous turn carried over during background_active stays neutral pending
  const prevTurnBg = describePlan(steps, "background_active", 10);
  assert.equal(prevTurnBg?.isFromPreviousTurn, true);
  assert.equal(prevTurnBg?.rows[1]?.state, "pending");
  assert.equal(prevTurnBg?.canDismiss, true);

  // 4. Only once truly stopped does an unfinished in_progress step fall back to paused + dismissible
  const stoppedPlan = describePlan(steps, "stopped", 1);
  assert.equal(stoppedPlan?.rows[1]?.state, "paused");
  assert.equal(stoppedPlan?.rows[1]?.title, "Step b");
  assert.equal(stoppedPlan?.headline?.state, "paused");
  assert.equal(stoppedPlan?.canDismiss, true);

  // 5. Once ALL steps are settled (completed/skipped), finished plans allow immediate dismissal
  //    even while foreground streaming finishes, and have no timer auto-dismiss.
  const settledSteps = [step("a", "completed", 2), step("b", "completed", 2), step("c", "skipped", 2)];
  const settledDuringTimer = describePlan(settledSteps, "background_active", 1);
  assert.equal(settledDuringTimer?.allSettled, true);
  assert.equal(settledDuringTimer?.canDismiss, true);

  const settledDuringDecision = describePlan(settledSteps, "awaiting_decision", 1);
  assert.equal(settledDuringDecision?.canDismiss, true);

  // Foreground streaming also collapses immediately and exposes manual dismiss without waiting for idle.
  const settledDuringForeground = describePlan(settledSteps, "foreground", 1);
  assert.equal(settledDuringForeground?.canDismiss, true);

  // Live transition: active -> all completed collapses immediately to collapsed single-line pill.
  const liveActive = reconcilePlanShelf(null, describePlan(steps, "foreground", 1), 1);
  const liveSettledTimer = reconcilePlanShelf(liveActive, settledDuringTimer, 1);
  assert.equal(liveSettledTimer?.open, false);
  assert.equal(liveSettledTimer?.autoCollapsed, true);
  assert.equal(liveSettledTimer?.dismissed, false);
});
