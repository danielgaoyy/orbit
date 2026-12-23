import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import {
  RESUME_BURST_COALESCE_MS,
  createAppResumeBus,
  createAutoRevalidateController,
  shouldRunWithTtl,
  type DocumentLike,
  type EventTargetLike,
  type TimerHandle,
} from "./auto-revalidate.ts";

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((r) => {
    resolve = r;
  });
  return { promise, resolve };
}

class FakeEventTarget implements EventTargetLike {
  private listeners = new Map<string, Set<() => void>>();

  addEventListener(type: string, listener: () => void): void {
    let set = this.listeners.get(type);
    if (!set) {
      set = new Set();
      this.listeners.set(type, set);
    }
    set.add(listener);
  }

  removeEventListener(type: string, listener: () => void): void {
    this.listeners.get(type)?.delete(listener);
  }

  listenerCount(type: string): number {
    return this.listeners.get(type)?.size ?? 0;
  }

  dispatch(type: string): void {
    for (const fn of Array.from(this.listeners.get(type) ?? [])) {
      fn();
    }
  }
}

class FakeDocument extends FakeEventTarget implements DocumentLike {
  visibilityState: string = "visible";
}

function createFakeTimers() {
  let nextId = 1;
  const tasks = new Map<number, { fn: () => void; ms: number }>();
  return {
    setTimer(fn: () => void, ms: number): TimerHandle {
      const id = nextId++;
      tasks.set(id, { fn, ms });
      return id;
    },
    clearTimer(id: TimerHandle): void {
      tasks.delete(id as number);
    },
    pendingCount(): number {
      return tasks.size;
    },
    runNext(): number | null {
      const first = tasks.entries().next();
      if (first.done) return null;
      const [id, task] = first.value;
      tasks.delete(id);
      task.fn();
      return task.ms;
    },
  };
}

describe("createAppResumeBus", () => {
  it("attaches a single window+document listener pair at 1 subscriber and detaches at 0", () => {
    const win = new FakeEventTarget();
    const doc = new FakeDocument();
    let clock = 1_000;
    const bus = createAppResumeBus({
      windowTarget: win,
      documentTarget: doc,
      now: () => clock,
    });

    assert.equal(win.listenerCount("focus"), 0);
    assert.equal(doc.listenerCount("visibilitychange"), 0);

    let hitsA = 0;
    let hitsB = 0;
    const unsubA = bus.subscribe(() => {
      hitsA += 1;
    });
    const unsubB = bus.subscribe(() => {
      hitsB += 1;
    });

    assert.equal(bus.getListenerCount(), 2);
    assert.equal(win.listenerCount("focus"), 1);
    assert.equal(doc.listenerCount("visibilitychange"), 1);

    win.dispatch("focus");
    assert.equal(hitsA, 1);
    assert.equal(hitsB, 1);

    // Burst within 250ms is coalesced into a single notification
    clock += RESUME_BURST_COALESCE_MS - 50;
    doc.dispatch("visibilitychange");
    assert.equal(hitsA, 1);
    assert.equal(hitsB, 1);

    // Hidden visibility events are ignored without consuming coalesce window
    clock += RESUME_BURST_COALESCE_MS + 10;
    doc.visibilityState = "hidden";
    doc.dispatch("visibilitychange");
    assert.equal(hitsA, 1);
    assert.equal(hitsB, 1);

    // Returning visible immediately fires because the hidden dispatch did not record
    doc.visibilityState = "visible";
    doc.dispatch("visibilitychange");
    assert.equal(hitsA, 2);
    assert.equal(hitsB, 2);

    unsubA();
    assert.equal(win.listenerCount("focus"), 1);
    assert.equal(doc.listenerCount("visibilitychange"), 1);

    unsubB();
    unsubB(); // idempotent
    assert.equal(bus.getListenerCount(), 0);
    assert.equal(win.listenerCount("focus"), 0);
    assert.equal(doc.listenerCount("visibilitychange"), 0);
  });
});

describe("shouldRunWithTtl", () => {
  it("allows first run, blocks inside TTL, and allows once TTL expires", () => {
    const map = new Map<string, number>();
    assert.equal(shouldRunWithTtl(map, "host-1", 60_000, 1_000), true);
    assert.equal(shouldRunWithTtl(map, "host-1", 60_000, 30_000), false);
    assert.equal(shouldRunWithTtl(map, "host-1", 60_000, 61_000), true);
    assert.equal(shouldRunWithTtl(map, "host-2", 60_000, 61_000), true);
  });
});

describe("createAutoRevalidateController", () => {
  it("enforces focus cooldown, single-flight concurrency, shouldSkip, and scopeKey resets", async () => {
    const win = new FakeEventTarget();
    const doc = new FakeDocument();
    let clock = 10_000;
    const bus = createAppResumeBus({
      windowTarget: win,
      documentTarget: doc,
      coalesceMs: 0,
      now: () => clock,
    });
    const timers = createFakeTimers();

    let skip = false;
    let calls = 0;
    let inFlight = deferred();

    const ctrl = createAutoRevalidateController(
      {
        scopeKey: "scope-a",
        focusCooldownMs: 5_000,
        shouldSkip: () => skip,
        onRevalidate: () => {
          calls += 1;
          inFlight = deferred();
          return inFlight.promise;
        },
      },
      {
        subscribeResume: (fn) => bus.subscribe(fn),
        documentTarget: doc,
        now: () => clock,
        setTimer: timers.setTimer,
        clearTimer: timers.clearTimer,
      },
    );

    // Mount resets cooldown clock so immediate focus does not double-fire
    clock += 1_000;
    win.dispatch("focus");
    assert.equal(calls, 0);

    // Once cooldown elapses, focus triggers one in-flight run
    clock += 4_000;
    win.dispatch("focus");
    assert.equal(calls, 1);

    // Subsequent triggers while in-flight are dropped even after cooldown passes
    clock += 10_000;
    win.dispatch("focus");
    assert.equal(calls, 1);

    inFlight.resolve();
    await Promise.resolve();
    await Promise.resolve();

    // shouldSkip blocks focus trigger
    skip = true;
    clock += 10_000;
    win.dispatch("focus");
    assert.equal(calls, 1);

    // markFresh extends cooldown
    skip = false;
    ctrl.markFresh();
    clock += 2_000;
    win.dispatch("focus");
    assert.equal(calls, 1);

    // Changing scopeKey resets lastRunAt so immediate focus is suppressed
    ctrl.update({
      scopeKey: "scope-b",
      focusCooldownMs: 5_000,
      shouldSkip: () => skip,
      onRevalidate: () => {
        calls += 1;
      },
    });
    clock += 1_000;
    win.dispatch("focus");
    assert.equal(calls, 1);

    clock += 4_000;
    win.dispatch("focus");
    assert.equal(calls, 2);

    ctrl.dispose();
    clock += 10_000;
    win.dispatch("focus");
    assert.equal(calls, 2);
    assert.equal(bus.getListenerCount(), 0);
  });

  it("chains visible-only polling after settlement, pauses when hidden, and respects maxPollTicks", async () => {
    const doc = new FakeDocument();
    const timers = createFakeTimers();
    let clock = 1_000;
    let pollRuns = 0;
    let currentTick = deferred();

    const ctrl = createAutoRevalidateController(
      {
        scopeKey: "poll-1",
        revalidateOnFocus: false,
        pollIntervalMs: 3_000,
        maxPollTicks: 2,
        onRevalidate: () => {
          pollRuns += 1;
          currentTick = deferred();
          return currentTick.promise;
        },
      },
      {
        documentTarget: doc,
        now: () => clock,
        setTimer: timers.setTimer,
        clearTimer: timers.clearTimer,
      },
    );

    assert.equal(timers.pendingCount(), 1);
    assert.equal(timers.runNext(), 3_000);
    assert.equal(pollRuns, 1);
    // Chained timeout is NOT scheduled until the active promise settles
    assert.equal(timers.pendingCount(), 0);

    currentTick.resolve();
    await Promise.resolve();
    await Promise.resolve();
    assert.equal(timers.pendingCount(), 1);

    // Hiding document clears pending poll timer immediately
    doc.visibilityState = "hidden";
    doc.dispatch("visibilitychange");
    assert.equal(timers.pendingCount(), 0);

    // Returning visible re-arms the poll timer
    doc.visibilityState = "visible";
    doc.dispatch("visibilitychange");
    assert.equal(timers.pendingCount(), 1);

    // Tick 2 hits maxPollTicks=2, so after settling no further poll timer is scheduled
    assert.equal(timers.runNext(), 3_000);
    assert.equal(pollRuns, 2);
    currentTick.resolve();
    await Promise.resolve();
    await Promise.resolve();
    assert.equal(timers.pendingCount(), 0);

    // Disabling pollIntervalMs clears any armed timer
    ctrl.update({
      scopeKey: "poll-2",
      revalidateOnFocus: false,
      pollIntervalMs: 3_000,
      onRevalidate: () => {},
    });
    assert.equal(timers.pendingCount(), 1);
    ctrl.update({
      scopeKey: "poll-2",
      revalidateOnFocus: false,
      pollIntervalMs: 0,
      onRevalidate: () => {},
    });
    assert.equal(timers.pendingCount(), 0);

    ctrl.dispose();
  });
});

const SRC_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");

function readSrc(relPath: string): string {
  return readFileSync(resolve(SRC_ROOT, relPath), "utf8");
}

describe("Zero-manual-refresh structural contracts", () => {
  it("keeps HostResourceActions free of resting Refresh triggers and documents auto-revalidate", () => {
    const primitivesSrc = readSrc("components/settings/settings-primitives.tsx");
    assert.doesNotMatch(primitivesSrc, /\bonRefresh\b/);
    assert.doesNotMatch(primitivesSrc, /<RefreshCw\b/);
    assert.match(primitivesSrc, /useAutoRevalidate/);

    const storeSrc = readSrc("state/orbit-store.ts");
    assert.match(storeSrc, /subscribeAppResume\(/);
  });

  it("removes resting manual Refresh buttons across Settings, Side Panel, Automations, Onboarding Step 2, and Plugin UI", () => {
    const cleanedFiles = [
      "components/settings/host-mcp-section.tsx",
      "components/settings/host-hooks-section.tsx",
      "components/settings/host-skills-section.tsx",
      "components/settings/host-rules-section.tsx",
      "components/settings/host-plugins-section.tsx",
      "components/settings/host-im-channels-section.tsx",
      "components/settings/host-voice-section.tsx",
      "components/settings/host-memory-section.tsx",
      "components/settings/instructions-section.tsx",
      "components/settings/host-lsp-section.tsx",
      "components/settings/host-guardian-section.tsx",
      "components/settings/host-personal-router-section.tsx",
      "components/settings/host-agents-section.tsx",
      "components/settings/host-usage-section.tsx",
      "components/side-panel/files-explorer-tab.tsx",
      "components/side-panel/file-viewer-tab.tsx",
      "components/side-panel/review-tab.tsx",
      "components/side-panel/git-pr-status-bar.tsx",
      "components/side-panel/workspace-board-tab.tsx",
      "components/side-panel/scripts-panel.tsx",
      "components/artifacts/artifacts-tab.tsx",
      "components/side-panel/side-question-tab.tsx",
      "components/side-panel/subagent-tab.tsx",
      "components/automations/automations-view.tsx",
      "components/automations/workflows-panel.tsx",
      "components/automations/event-triggers-section.tsx",
      "components/composer/composer-quota-pill.tsx",
      "components/plugins/plugin-ui-renderer.tsx",
    ];

    for (const relPath of cleanedFiles) {
      const src = readSrc(relPath);
      assert.doesNotMatch(src, /<RefreshCw\b/, `${relPath} should not render <RefreshCw />`);
      assert.doesNotMatch(src, /\bonRefresh=/, `${relPath} should not pass onRefresh`);
    }

    const quotaPillSrc = readSrc("components/composer/composer-quota-pill.tsx");
    assert.match(quotaPillSrc, /useAutoRevalidate/);
    assert.doesNotMatch(quotaPillSrc, /openSettings/);

    // Minimalist 1-step Welcome Guide relies on auto-revalidation and keeps local Retry & error Retry
    const onboardingSrc = readSrc("components/onboarding/onboarding-guide.tsx");
    const cliSetupSrc = readSrc("components/onboarding/cli-setup-card.tsx");
    assert.doesNotMatch(onboardingSrc, /t\("common\.refresh"\)/);
    assert.match(onboardingSrc, /t\("onboarding\.retryLocal"\)/);
    assert.match(cliSetupSrc, /useAutoRevalidate/);
    assert.match(cliSetupSrc, /t\("common\.retry"\)/);

    // Legitimate domain actions remain intact
    assert.match(readSrc("components/settings/host-lsp-section.tsx"), /<RotateCw\b/);
    assert.match(readSrc("components/settings/host-agents-section.tsx"), /refreshProviderModelsNow/);
    assert.match(readSrc("components/settings/host-agents-section.tsx"), /updateCliHarnesses/);
    assert.match(readSrc("components/settings/host-agents-section.tsx"), /refreshRecommendedTaskRouting/);
    assert.match(readSrc("components/side-panel/file-viewer-tab.tsx"), /reloadWorkspaceFileFromConflict/);
    assert.match(readSrc("state/slices/workspace-slice.ts"), /requestFileReload/);
  });
});
