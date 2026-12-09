import { useSyncExternalStore } from "react";

export interface SingletonClock {
  subscribe: (listener: () => void) => () => void;
  getSnapshot: () => number;
  getServerSnapshot: () => number;
}

/**
 * Shared factory for visibility-aware singleton interval clocks.
 * Automatically pauses intervals while `document.hidden` is true, resyncs immediately
 * upon becoming visible, and tears down timers + listeners when subscriber count drops to 0.
 */
export function createSingletonClock(intervalMs: number): SingletonClock {
  const listeners = new Set<() => void>();
  let now = Date.now();
  let intervalId: number | null = null;

  function tick(): void {
    if (typeof document !== "undefined" && document.hidden) return;
    now = Date.now();
    for (const listener of listeners) {
      listener();
    }
  }

  function stop(): void {
    if (intervalId !== null && typeof window !== "undefined") {
      window.clearInterval(intervalId);
    }
    intervalId = null;
  }

  function syncVisibility(): void {
    if (typeof document !== "undefined" && document.hidden) {
      stop();
    } else if (intervalId === null && typeof window !== "undefined") {
      intervalId = window.setInterval(tick, intervalMs);
      tick();
    }
  }

  function subscribe(listener: () => void): () => void {
    listeners.add(listener);
    if (listeners.size === 1 && typeof window !== "undefined") {
      if (typeof document !== "undefined") {
        document.addEventListener("visibilitychange", syncVisibility);
      }
      syncVisibility();
    }
    return () => {
      listeners.delete(listener);
      if (listeners.size === 0) {
        if (typeof document !== "undefined") {
          document.removeEventListener("visibilitychange", syncVisibility);
        }
        stop();
      }
    };
  }

  return {
    subscribe,
    getSnapshot: () => {
      if (intervalId === null && listeners.size === 0) {
        const fresh = Date.now();
        if (Math.abs(fresh - now) >= intervalMs) {
          now = fresh;
        }
      }
      return now;
    },
    getServerSnapshot: () => Date.now(),
  };
}

const noopSubscribe = () => () => {};

/** 1-second singleton clock for live elapsed durations and timer countdowns. */
export const liveSecondClock = createSingletonClock(1_000);

/** 15-second singleton clock for recent relative timestamps (< 1h). */
export const recentRelativeClock = createSingletonClock(15_000);

/** 30-second singleton clock for sidebar & archived relative timestamps. */
export const sidebarRelativeClock = createSingletonClock(30_000);

/** 60-second singleton clock for older relative timestamps (>= 1h). */
export const slowRelativeClock = createSingletonClock(60_000);

export function useSingletonClock(clock: SingletonClock, enabled: boolean): number {
  return useSyncExternalStore(
    enabled ? clock.subscribe : noopSubscribe,
    clock.getSnapshot,
    clock.getServerSnapshot,
  );
}

export function useLiveSecondClock(enabled: boolean): number {
  return useSingletonClock(liveSecondClock, enabled);
}

export function useSidebarRelativeClock(enabled: boolean): number {
  return useSingletonClock(sidebarRelativeClock, enabled);
}
