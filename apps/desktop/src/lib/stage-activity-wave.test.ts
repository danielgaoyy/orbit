import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { Children, createElement, isValidElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer, type ViteDevServer } from "vite";
import {
  summarizeActiveSubagents,
  summarizeStageLiveActivity,
} from "../components/stage/stage-activity-wave-model.ts";
import { ensureAllLocalesLoaded } from "./i18n/index.ts";
import type { StageTurnView } from "./orbit-ipc.ts";

let server: ViteDevServer;

before(async () => {
  await ensureAllLocalesLoaded();
  server = await createServer({
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
    plugins: [
      {
        name: "test-stage-activity-wave-store",
        enforce: "pre",
        load(id) {
          if (id.endsWith("/state/orbit-store.ts")) {
            return `
              export const actionsLog = [];
              export const orbitActions = {
                openArtifactsTab: () => {},
                openSubagentTab: (record) => actionsLog.push({ type: "openSubagentTab", record }),
                toggleOverviewPanel: (open) => {
                  actionsLog.push({ type: "toggleOverviewPanel", open });
                  if (state.stageCanDockOverview) state.overviewDesktopOpenPref = open ?? !state.overviewDesktopOpenPref;
                  else state.overviewPopoverOpen = open ?? !state.overviewPopoverOpen;
                },
                toggleOverviewSection: (section) => {
                  actionsLog.push({ type: "toggleOverviewSection", section });
                  state.overviewCollapsedSections[section] = !state.overviewCollapsedSections[section];
                },
              };
              export const state = {
                hostDetails: { local: { host: { host_id: "local" }, agents: [{ agent_id: "ag_child" }], conditional_timers: [], goal_runs: [] } },
                stages: {},
                stageCanDockOverview: true,
                overviewDesktopOpenPref: false,
                overviewPopoverOpen: false,
                overviewCollapsedSections: { subagents: true, tasks: false, goals: false },
              };
              export const useOrbitSelector = (selector) => selector(state);
              export const getOrbitState = () => state;
            `;
          }
          return null;
        },
      },
    ],
  });
});

after(async () => {
  await server?.close();
});

function renderWave(component: { type: (props: object) => ReactNode }, props: object) {
  const clicks: Array<() => void> = [];
  function collectClicks(node: ReactNode) {
    Children.forEach(node, (child) => {
      if (!isValidElement<{ onClick?: () => void; children?: ReactNode }>(child)) return;
      if (child.props.onClick) clicks.push(child.props.onClick);
      collectClicks(child.props.children);
    });
  }
  function Harness() {
    clicks.length = 0;
    const tree = component.type(props);
    collectClicks(tree);
    return tree;
  }
  return { html: renderToStaticMarkup(createElement(Harness)), clicks };
}

describe("summarizeStageLiveActivity", () => {
  it("returns null when idle", () => {
    assert.equal(
      summarizeStageLiveActivity({
        runningSubagentsCount: 0,
        awaitingSubagentsCount: 0,
        runningBackgroundTasks: [],
        armedTimersCount: 0,
        hasActiveGoal: false,
      }),
      null,
    );
  });

  it("summarizes singular and plural running subagents across en, zh-CN, and ja", () => {
    const enOne = summarizeStageLiveActivity(
      {
        runningSubagentsCount: 1,
        awaitingSubagentsCount: 0,
        runningBackgroundTasks: [],
        armedTimersCount: 0,
        hasActiveGoal: false,
      },
      "en",
    );
    assert.equal(enOne?.text, "1 subagent running");
    assert.equal(enOne?.tone, "normal");
    assert.equal(enOne?.primarySection, "subagents");

    const enMany = summarizeStageLiveActivity(
      {
        runningSubagentsCount: 3,
        awaitingSubagentsCount: 0,
        runningBackgroundTasks: [],
        armedTimersCount: 0,
        hasActiveGoal: false,
      },
      "en",
    );
    assert.equal(enMany?.text, "3 subagents running");

    assert.equal(
      summarizeStageLiveActivity(
        {
          runningSubagentsCount: 2,
          awaitingSubagentsCount: 0,
          runningBackgroundTasks: [],
          armedTimersCount: 0,
          hasActiveGoal: false,
        },
        "zh-CN",
      )?.text,
      "2 个子代理运行中",
    );

    assert.equal(
      summarizeStageLiveActivity(
        {
          runningSubagentsCount: 2,
          awaitingSubagentsCount: 0,
          runningBackgroundTasks: [],
          armedTimersCount: 0,
          hasActiveGoal: false,
        },
        "ja",
      )?.text,
      "サブエージェント 2 件実行中",
    );
  });

  it("prioritizes awaiting approval subagents first with warning tone", () => {
    const summary = summarizeStageLiveActivity({
      runningSubagentsCount: 2,
      awaitingSubagentsCount: 1,
      runningBackgroundTasks: [{ id: "bg-1", title: "cargo test" }],
      armedTimersCount: 0,
      hasActiveGoal: false,
    });
    assert.ok(summary);
    assert.equal(summary.tone, "warning");
    assert.equal(summary.primarySection, "subagents");
    assert.equal(
      summary.text,
      "1 subagent awaiting approval · 2 subagents running · 1 background task running",
    );
    assert.equal(summary.parts[0]?.kind, "awaiting_subagents");
    assert.equal(summary.parts[0]?.tone, "warning");
    assert.equal(summary.secondaryHint, null);

    const manyAwaiting = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 2,
      runningBackgroundTasks: [],
      armedTimersCount: 0,
      hasActiveGoal: false,
    });
    assert.equal(manyAwaiting?.text, "2 subagents awaiting approval");
    assert.equal(manyAwaiting?.tone, "warning");
  });

  it("shows a concise secondary hint only for a single background task without active subagents", () => {
    const singleWithTitle = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [{ id: "bg-1", title: "Run test suite", command: "cargo test" }],
      armedTimersCount: 0,
      hasActiveGoal: false,
    });
    assert.ok(singleWithTitle);
    assert.equal(singleWithTitle.text, "1 background task running");
    assert.equal(singleWithTitle.secondaryHint, "Run test suite");
    assert.equal(singleWithTitle.primarySection, "tasks");

    const singleWithCommandFallback = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [{ id: "bg-2", title: "", command: "npm   run   build" }],
      armedTimersCount: 0,
      hasActiveGoal: false,
    });
    assert.equal(singleWithCommandFallback?.secondaryHint, "npm run build");

    const pluralTasks = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [
        { id: "bg-1", title: "Build client" },
        { id: "bg-2", title: "Watch logs" },
      ],
      armedTimersCount: 0,
      hasActiveGoal: false,
    });
    assert.equal(pluralTasks?.text, "2 background tasks running");
    assert.equal(pluralTasks?.secondaryHint, null);
  });

  it("shows armed timers and standalone active goal only when foreground is idle", () => {
    const timerIdle = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [],
      armedTimersCount: 1,
      hasActiveGoal: true,
      isForegroundRunning: false,
    });
    assert.equal(timerIdle?.text, "1 timer waiting");
    assert.equal(timerIdle?.primarySection, "goals");

    const timersMany = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [],
      armedTimersCount: 2,
      hasActiveGoal: false,
      isForegroundRunning: false,
    });
    assert.equal(timersMany?.text, "2 timers waiting");

    const goalOnlyIdle = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [],
      armedTimersCount: 0,
      hasActiveGoal: true,
      isForegroundRunning: false,
    });
    assert.equal(goalOnlyIdle?.text, "Goal active");
    assert.equal(goalOnlyIdle?.primarySection, "goals");

    // During foreground streaming, non-blocking background items (subagents, bg tasks, timers, goals)
    // stay suppressed so the stream never stacks a second animated status row below live steps.
    assert.equal(
      summarizeStageLiveActivity({
        runningSubagentsCount: 1,
        awaitingSubagentsCount: 0,
        runningBackgroundTasks: [{ id: "bg-1", title: "dev server" }],
        armedTimersCount: 2,
        hasActiveGoal: true,
        isForegroundRunning: true,
      }),
      null,
    );

    // Blocking awaiting-approval subagents STILL surface while foreground is running.
    const awaitingDuringStreaming = summarizeStageLiveActivity({
      runningSubagentsCount: 2,
      awaitingSubagentsCount: 1,
      runningBackgroundTasks: [{ id: "bg-1", title: "dev server" }],
      armedTimersCount: 2,
      hasActiveGoal: true,
      isForegroundRunning: true,
    });
    assert.equal(awaitingDuringStreaming?.text, "1 subagent awaiting approval");
    assert.equal(awaitingDuringStreaming?.tone, "warning");
    assert.equal(awaitingDuringStreaming?.secondaryHint, null);
  });

  it("summarizes active subagents prioritizing awaiting_permission for firstActive and tracking soleActive", () => {
    const running = { id: "a", status: "running" };
    const awaiting = { id: "b", status: "awaiting_permission" };
    const done = { id: "c", status: "completed" };

    const one = summarizeActiveSubagents([done, running]);
    assert.equal(one.runningCount, 1);
    assert.equal(one.awaitingCount, 0);
    assert.equal(one.soleActive, running);
    assert.equal(one.firstActive, running);

    const two = summarizeActiveSubagents([running, awaiting, done]);
    assert.equal(two.runningCount, 1);
    assert.equal(two.awaitingCount, 1);
    assert.equal(two.soleActive, null);
    assert.equal(two.firstActive, awaiting);
  });

  it("merges and deduplicates native schedule timer background tasks with conditional_timers", () => {
    // 1. Native `schedule` timer (kind="timer") alone surfaces as "1 timer waiting" with concise hint
    //    and routes Overview clicks to "tasks" (where OverviewBackgroundTaskRow renders it), NOT "1 background task running".
    const nativeOnly = summarizeStageLiveActivity(
      {
        runningSubagentsCount: 0,
        awaitingSubagentsCount: 0,
        runningBackgroundTasks: [{ id: "bg:task-1", kind: "timer", title: "Timer · 5m" }],
        armedTimersCount: 0,
        hasActiveGoal: false,
        isForegroundRunning: false,
      },
      "en",
    );
    assert.equal(nativeOnly?.text, "1 timer waiting");
    assert.equal(nativeOnly?.secondaryHint, "Timer · 5m");
    assert.equal(nativeOnly?.primarySection, "tasks");
    assert.deepEqual(nativeOnly?.parts.map((p) => p.kind), ["timers"]);

    const nativeOnlyZh = summarizeStageLiveActivity(
      {
        runningSubagentsCount: 0,
        awaitingSubagentsCount: 0,
        runningBackgroundTasks: [{ id: "bg:task-1", kind: "timer", title: "Timer · 5m" }],
        armedTimersCount: 0,
        hasActiveGoal: false,
        isForegroundRunning: false,
      },
      "zh-CN",
    );
    assert.equal(nativeOnlyZh?.text, "1 个定时器等待中");
    assert.equal(nativeOnlyZh?.secondaryHint, "Timer · 5m");

    // 2. 1 provider-native schedule timer + 1 independent Orbit conditional_timer sum accurately to 2,
    //    while duplicate native IDs or synthetic wakeup timer fallbacks never double-count.
    const combinedIndependent = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [{ id: "bg:task-1", kind: "timer", title: "Timer · 5m" }],
      armedTimersCount: 1,
      hasActiveGoal: false,
      isForegroundRunning: false,
    });
    assert.equal(combinedIndependent?.text, "2 timers waiting");
    assert.equal(combinedIndependent?.secondaryHint, null);
    assert.deepEqual(combinedIndependent?.parts.map((p) => p.kind), ["timers"]);
    assert.equal(combinedIndependent?.primarySection, "goals");

    const duplicateNativeId = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [
        { id: "bg:task-1", kind: "timer", title: "Timer · 5m" },
        { id: "bg:task-1", kind: "timer", title: "Timer · 5m" },
      ],
      armedTimersCount: 0,
      hasActiveGoal: false,
      isForegroundRunning: false,
    });
    assert.equal(duplicateNativeId?.text, "1 timer waiting");
    assert.equal(duplicateNativeId?.secondaryHint, "Timer · 5m");

    // Synthetic wakeup summary row parses explicit plural timer counts ("Waiting for 3 timers")
    // and sums accurately with independent Orbit conditional_timers (never under-counting).
    const syntheticMultiOnly = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [{ id: "wakeup:ag_1", kind: "wakeup", title: "Waiting for 3 timers" }],
      armedTimersCount: 0,
      hasActiveGoal: false,
      isForegroundRunning: false,
    });
    assert.equal(syntheticMultiOnly?.text, "3 timers waiting");
    assert.equal(syntheticMultiOnly?.primarySection, "tasks");

    const syntheticPlusConditional = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [{ id: "wakeup:ag_1", kind: "wakeup", title: "Waiting for 3 timers" }],
      armedTimersCount: 1,
      hasActiveGoal: false,
      isForegroundRunning: false,
    });
    assert.equal(syntheticPlusConditional?.text, "4 timers waiting");
    assert.equal(syntheticPlusConditional?.secondaryHint, null);
    assert.equal(syntheticPlusConditional?.primarySection, "goals");

    // When a concrete provider timer row IS present alongside a synthetic wakeup fallback,
    // concrete entries take precedence without double-counting the synthetic row.
    const concreteOverridesWakeup = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [
        { id: "bg:task-1", kind: "timer", title: "Timer · 5m" },
        { id: "wakeup:ag_1", kind: "wakeup", title: "Waiting for 1 timer" },
      ],
      armedTimersCount: 0,
      hasActiveGoal: false,
      isForegroundRunning: false,
    });
    assert.equal(concreteOverridesWakeup?.text, "1 timer waiting");
    assert.equal(concreteOverridesWakeup?.secondaryHint, "Timer · 5m");

    // 3. A shell background task alongside a native timer shows each cleanly once.
    const mixed = summarizeStageLiveActivity({
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [
        { id: "bg:shell-1", kind: "shell", title: "Run cargo test" },
        { id: "bg:timer-1", kind: "timer", title: "Timer · 5m" },
      ],
      armedTimersCount: 0,
      hasActiveGoal: false,
      isForegroundRunning: false,
    });
    assert.equal(mixed?.text, "1 background task running · 1 timer waiting");
    assert.equal(mixed?.secondaryHint, null);
    assert.equal(mixed?.primarySection, "tasks");
  });
});

describe("StageActivityWave SSR rendering and interactions", () => {
  it("renders nothing when idle and calm text-only status markup with accessibility when active", async () => {
    const { StageActivityWave } = await server.ssrLoadModule(
      "/src/components/stage/stage-activity-wave.tsx",
    );

    const idle = renderWave(StageActivityWave, {
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [],
      armedTimersCount: 0,
      hasActiveGoal: false,
    });
    assert.equal(idle.html, "");

    let clicked = 0;
    const active = renderWave(StageActivityWave, {
      runningSubagentsCount: 1,
      awaitingSubagentsCount: 0,
      runningBackgroundTasks: [],
      armedTimersCount: 0,
      hasActiveGoal: false,
      overviewTrigger: true,
      onClick: () => {
        clicked += 1;
      },
    });
    assert.match(active.html, /data-slot="stage-activity-wave"/);
    assert.match(active.html, /role="status"/);
    assert.match(active.html, /aria-live="polite"/);
    assert.doesNotMatch(
      active.html,
      /data-slot="stage-activity-wave-dot"|animate-pulse|orbit-activity-ripple-ring/,
    );
    assert.match(active.html, /data-overview-trigger="true"/);
    assert.match(active.html, /inline-flex max-w-full/);
    assert.match(active.html, /shimmer/);
    assert.match(active.html, /1 subagent running/);
    assert.doesNotMatch(active.html, /Overview|hover:bg-accent|orbit-press|w-\[calc\(100%\+14px\)\]/);
    assert.equal(active.html.match(/<button\b/g)?.length, 1);
    assert.equal(active.clicks.length, 1);
    active.clicks[0]();
    assert.equal(clicked, 1);

    // Warning state shifts awaiting text to warning tone without a leading dot or clickable button when onClick omitted.
    const awaiting = renderWave(StageActivityWave, {
      runningSubagentsCount: 0,
      awaitingSubagentsCount: 1,
      runningBackgroundTasks: [{ id: "bg-1", title: "cargo build" }],
      armedTimersCount: 0,
      hasActiveGoal: false,
    });
    assert.match(awaiting.html, /data-tone="warning"/);
    assert.match(awaiting.html, /text-signal-warning/);
    assert.doesNotMatch(awaiting.html, /stage-activity-wave-dot|animate-pulse/);
    assert.match(awaiting.html, /1 subagent awaiting approval/);
    assert.match(awaiting.html, /1 background task running/);
    assert.doesNotMatch(awaiting.html, /<button\b|Overview/);
  });

  it("makes StreamStageActivityWave clickable only while the Overview preview card is hidden", async () => {
    const { StreamStageActivityWave } = await server.ssrLoadModule(
      "/src/components/stage/stage-activity-wave.tsx",
    );
    const { actionsLog: rawLog, state } = await server.ssrLoadModule("/src/state/orbit-store.ts");
    const actionsLog = rawLog as Array<{
      type: string;
      open?: boolean;
      section?: string;
      record?: { childAgentId?: string };
    }>;
    const soleChild = {
      key: "managed:local:ag_child",
      callId: "call-1",
      title: "Reviewer",
      promptPreview: "Review PR",
      childAgentId: "ag_child",
      childHostId: "local",
      providerSubagentId: null,
      status: "running",
      isManaged: true,
    };

    // 1. Overview closed + subagents collapsed -> clickable inline text opens Overview AND expands subagents
    actionsLog.length = 0;
    state.stageCanDockOverview = true;
    state.overviewDesktopOpenPref = false;
    state.overviewPopoverOpen = false;
    state.overviewCollapsedSections.subagents = true;
    const closedWave = renderWave(StreamStageActivityWave, {
      hostId: "local",
      agentId: "parent",
      sessionSubagents: [soleChild],
      runningBackgroundTasks: [],
      isForegroundRunning: false,
    });
    assert.equal(closedWave.clicks.length, 1);
    assert.equal(closedWave.html.match(/<button\b/g)?.length, 1);
    assert.match(closedWave.html, /data-overview-trigger="true"/);
    closedWave.clicks[0]();
    assert.deepEqual([...actionsLog], [
      { type: "toggleOverviewPanel", open: true },
      { type: "toggleOverviewSection", section: "subagents" },
    ]);

    // 2. Overview docked & visible -> plain non-clickable status text (no button)
    actionsLog.length = 0;
    const dockedOpenWave = renderWave(StreamStageActivityWave, {
      hostId: "local",
      agentId: "parent",
      sessionSubagents: [soleChild],
      runningBackgroundTasks: [],
      isForegroundRunning: false,
    });
    assert.equal(dockedOpenWave.clicks.length, 0);
    assert.doesNotMatch(dockedOpenWave.html, /<button\b|data-overview-trigger/);

    // 3. Narrow popover mode: non-clickable when popover open, clickable again when popover closed
    state.stageCanDockOverview = false;
    state.overviewPopoverOpen = true;
    const popoverOpenWave = renderWave(StreamStageActivityWave, {
      hostId: "local",
      agentId: "parent",
      sessionSubagents: [soleChild],
      runningBackgroundTasks: [],
      isForegroundRunning: false,
    });
    assert.equal(popoverOpenWave.clicks.length, 0);
    assert.doesNotMatch(popoverOpenWave.html, /<button\b|data-overview-trigger/);

    state.overviewPopoverOpen = false;
    const popoverClosedWave = renderWave(StreamStageActivityWave, {
      hostId: "local",
      agentId: "parent",
      sessionSubagents: [soleChild],
      runningBackgroundTasks: [],
      isForegroundRunning: false,
    });
    assert.equal(popoverClosedWave.clicks.length, 1);
    assert.equal(popoverClosedWave.html.match(/<button\b/g)?.length, 1);

    // 4. Foreground running with only non-blocking subagents/tasks renders bottom cushion spacer only
    const spacer = renderWave(StreamStageActivityWave, {
      hostId: "local",
      agentId: "parent",
      sessionSubagents: [soleChild],
      runningBackgroundTasks: [{ id: "bg-1", title: "cargo test" }],
      isForegroundRunning: true,
    });
    assert.match(spacer.html, /h-\[32px\]/);
    assert.doesNotMatch(spacer.html, /data-slot="stage-activity-wave"/);

    // 5. Foreground running WITH an awaiting-approval subagent still surfaces warning line
    const awaitingDuringForeground = renderWave(StreamStageActivityWave, {
      hostId: "local",
      agentId: "parent",
      sessionSubagents: [{ ...soleChild, status: "awaiting_permission" }],
      runningBackgroundTasks: [{ id: "bg-1", title: "cargo test" }],
      isForegroundRunning: true,
    });
    assert.match(awaitingDuringForeground.html, /data-slot="stage-activity-wave"/);
    assert.match(awaitingDuringForeground.html, /data-tone="warning"/);
    assert.match(awaitingDuringForeground.html, /1 subagent awaiting approval/);
    assert.doesNotMatch(awaitingDuringForeground.html, /background task/);
  });

  it("suppresses duplicate background-wait trailing activity inside TurnStageSection", async () => {
    const { TurnStageSection } = await server.ssrLoadModule(
      "/src/components/stage/stage-turn-card.tsx",
    );
    const turn: StageTurnView = {
      key: "turn-bg-wait",
      turn_index: 0,
      anchor_seq: 1,
      user_prompt: null,
      is_compaction_command: false,
      folded_steps: [],
      work_counts: {
        edited_file_count: 0,
        created_file_count: 0,
        command_count: 0,
        read_file_count: 0,
        search_count: 0,
        subagent_count: 0,
        mcp_server_count: 0,
        other_tool_count: 0,
        thought_count: 0,
        narration_count: 0,
        action_steps: 0,
        total_steps: 0,
        failed_count: 0,
        denied_count: 0,
        unrecovered_failure_count: 0,
        additions: 0,
        deletions: 0,
      },
      work_summary_label: "",
      work_summary_live_label: "",
      work_summary_includes_failure: false,
      thought_duration_ms: null,
      turn_duration_ms: null,
      work_duration_ms: null,
      terminal_reply: null,
      notices: [],
      compactions: [],
      live_segments: [
        {
          kind: "assistant_message",
          key: "msg-1",
          item: {
            item_type: "assistant_message",
            seq: 2,
            item_id: "msg-1",
            text: "Started the background build.",
            streaming: false,
            blocks: [
              {
                kind: "paragraph",
                spans: [
                  {
                    text: "Started the background build.",
                    bold: false,
                    italic: false,
                    strikethrough: false,
                    inline_code: false,
                    link_url: null,
                  },
                ],
              },
            ],
            timestamp_ms: 1000,
          },
        },
        {
          kind: "wakeup",
          key: "wakeup-1",
          label: "Waiting for background task",
        },
      ],
      turn_diffs: [],
      has_error: false,
      has_unrecovered_error: false,
      has_active_item: true,
      started_at_ms: 1000,
      completed_at_ms: null,
      latest_activity_ms: 1000,
      latest_visible_progress_ms: 1000,
    };

    const html = renderToStaticMarkup(
      createElement(TurnStageSection, {
        turn,
        isTurnActive: true,
        isLastTurn: true,
        agentStatusLabel: "Running (background task)",
        hasLiveBackgroundTasks: true,
        isNetworkOffline: false,
        autoFoldCompleted: true,
        hostId: "local",
        cwd: "/tmp/repo",
        agentId: "ag_1",
        thinkingSignature: "",
        getThinkingDurationMs: () => null,
        holdViewport: () => {},
        onRequestRewind: () => {},
        onPreviewImage: () => {},
      }),
    );
    assert.match(html, /Started the background build/);
    assert.doesNotMatch(html, /Thinking…|Waiting for background task|Working…/);
  });
});
