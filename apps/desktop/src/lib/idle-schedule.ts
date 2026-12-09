/**
 * Schedules non-critical background work outside the initial cold-boot frame window.
 * Waits `delayMs` first so cold-boot paint & hydration stay crisp, then runs inside
 * `requestIdleCallback` when available. Returns a cancellation function.
 */
export function scheduleIdleTask(task: () => void, delayMs = 2000): () => void {
  if (typeof window === "undefined") {
    return () => {};
  }
  let cancelled = false;
  let idleId: number | null = null;
  const win = window as Window & {
    requestIdleCallback?: (cb: () => void, opts?: { timeout: number }) => number;
    cancelIdleCallback?: (id: number) => void;
  };
  const timerId = window.setTimeout(() => {
    if (cancelled) return;
    if (typeof win.requestIdleCallback === "function") {
      idleId = win.requestIdleCallback(
        () => {
          if (!cancelled) task();
        },
        { timeout: 1500 },
      );
    } else {
      task();
    }
  }, delayMs);

  return () => {
    cancelled = true;
    window.clearTimeout(timerId);
    if (idleId !== null && typeof win.cancelIdleCallback === "function") {
      win.cancelIdleCallback(idleId);
    }
  };
}
