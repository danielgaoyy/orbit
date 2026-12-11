import { useCallback, useEffect, useRef } from "react";

export const RESUME_BURST_COALESCE_MS = 250;

export interface EventTargetLike {
  addEventListener(type: string, listener: () => void): void;
  removeEventListener(type: string, listener: () => void): void;
}

export interface DocumentLike extends EventTargetLike {
  readonly visibilityState?: string;
}

export interface AppResumeBus {
  subscribe(listener: () => void): () => void;
  getListenerCount(): number;
}

export function createAppResumeBus(opts?: {
  windowTarget?: EventTargetLike | null;
  documentTarget?: DocumentLike | null;
  coalesceMs?: number;
  now?: () => number;
}): AppResumeBus {
  const coalesceMs = opts?.coalesceMs ?? RESUME_BURST_COALESCE_MS;
  const now = opts?.now ?? (() => Date.now());
  const listeners = new Set<() => void>();
  let attached = false;
  let lastNotifiedAt = -Infinity;

  const getWindowTarget = (): EventTargetLike | null =>
    opts && "windowTarget" in opts
      ? (opts.windowTarget ?? null)
      : typeof window !== "undefined"
        ? window
        : null;

  const getDocumentTarget = (): DocumentLike | null =>
    opts && "documentTarget" in opts
      ? (opts.documentTarget ?? null)
      : typeof document !== "undefined"
        ? document
        : null;

  const handleResumeEvent = () => {
    const doc = getDocumentTarget();
    if (doc?.visibilityState === "hidden") return;
    const ts = now();
    if (ts - lastNotifiedAt < coalesceMs) return;
    lastNotifiedAt = ts;
    for (const listener of Array.from(listeners)) {
      try {
        listener();
      } catch {
        // Isolate subscriber errors so sibling subscribers still run
      }
    }
  };

  const attach = () => {
    if (attached) return;
    const win = getWindowTarget();
    const doc = getDocumentTarget();
    if (!win && !doc) return;
    win?.addEventListener("focus", handleResumeEvent);
    doc?.addEventListener("visibilitychange", handleResumeEvent);
    attached = true;
  };

  const detach = () => {
    if (!attached) return;
    const win = getWindowTarget();
    const doc = getDocumentTarget();
    win?.removeEventListener("focus", handleResumeEvent);
    doc?.removeEventListener("visibilitychange", handleResumeEvent);
    attached = false;
  };

  return {
    subscribe(listener: () => void): () => void {
      listeners.add(listener);
      if (listeners.size === 1) {
        attach();
      }
      let unsubscribed = false;
      return () => {
        if (unsubscribed) return;
        unsubscribed = true;
        listeners.delete(listener);
        if (listeners.size === 0) {
          detach();
        }
      };
    },
    getListenerCount(): number {
      return listeners.size;
    },
  };
}

const defaultResumeBus = createAppResumeBus();

/**
 * Subscribes to a single shared `window.focus` + `document.visibilitychange` multiplexer.
 * Listeners are attached only while `count > 0`, ignore hidden documents, and coalesce
 * rapid focus+visibility bursts within 250ms into a single wakeup.
 */
export function subscribeAppResume(listener: () => void): () => void {
  return defaultResumeBus.subscribe(listener);
}

/**
 * Returns true if `ttlMs` has elapsed since the last recorded run for `key`,
 * recording `now` on grant. Used to gate expensive daemon probes across mounts/focus.
 */
export function shouldRunWithTtl(
  lastRunMap: Map<string, number>,
  key: string,
  ttlMs: number,
  now = Date.now(),
): boolean {
  const prev = lastRunMap.get(key);
  if (prev !== undefined && now - prev < ttlMs) {
    return false;
  }
  lastRunMap.set(key, now);
  return true;
}

export interface AutoRevalidateControllerOptions {
  scopeKey: string;
  enabled?: boolean;
  revalidateOnFocus?: boolean;
  focusCooldownMs?: number;
  pollIntervalMs?: number;
  maxPollTicks?: number;
  shouldSkip?: () => boolean;
  onRevalidate: () => void | Promise<unknown>;
}

export type TimerHandle = ReturnType<typeof setTimeout> | number;

export interface AutoRevalidateControllerDeps {
  subscribeResume?: (listener: () => void) => () => void;
  documentTarget?: DocumentLike | null;
  now?: () => number;
  setTimer?: (fn: () => void, ms: number) => TimerHandle;
  clearTimer?: (id: TimerHandle) => void;
}

export interface AutoRevalidateController {
  markFresh(): void;
  trigger(reason: "focus" | "poll"): boolean;
  update(nextOpts: AutoRevalidateControllerOptions): void;
  dispose(): void;
}

export function createAutoRevalidateController(
  initialOpts: AutoRevalidateControllerOptions,
  deps?: AutoRevalidateControllerDeps,
): AutoRevalidateController {
  const subscribeResumeFn = deps?.subscribeResume ?? subscribeAppResume;
  const getDoc = (): DocumentLike | null =>
    deps && "documentTarget" in deps
      ? (deps.documentTarget ?? null)
      : typeof document !== "undefined"
        ? document
        : null;
  const now = deps?.now ?? (() => Date.now());
  const setTimerFn =
    deps?.setTimer ??
    ((fn: () => void, ms: number) =>
      typeof window !== "undefined" ? window.setTimeout(fn, ms) : setTimeout(fn, ms));
  const clearTimerFn =
    deps?.clearTimer ??
    ((id: TimerHandle) => {
      if (typeof window !== "undefined") {
        window.clearTimeout(id as number);
      } else {
        clearTimeout(id as ReturnType<typeof setTimeout>);
      }
    });

  let opts = { ...initialOpts };
  let disposed = false;
  let generation = 0;
  let inFlight = false;
  let lastRunAt = now();
  let pollTicks = 0;
  let pollTimer: TimerHandle | null = null;
  let unsubResume: (() => void) | null = null;
  let visibilityAttached = false;

  const isHidden = () => getDoc()?.visibilityState === "hidden";
  const isEnabled = () => opts.enabled ?? true;
  const isFocusEnabled = () => opts.revalidateOnFocus ?? true;
  const getFocusCooldownMs = () => opts.focusCooldownMs ?? 15_000;
  const getPollIntervalMs = () => opts.pollIntervalMs ?? 0;

  const clearPollTimer = () => {
    if (pollTimer !== null) {
      clearTimerFn(pollTimer);
      pollTimer = null;
    }
  };

  const canPollMore = () =>
    !disposed &&
    isEnabled() &&
    getPollIntervalMs() > 0 &&
    !isHidden() &&
    (opts.maxPollTicks === undefined || pollTicks < opts.maxPollTicks);

  const schedulePollIfNeeded = () => {
    clearPollTimer();
    if (inFlight || !canPollMore()) return;
    pollTimer = setTimerFn(() => {
      pollTimer = null;
      trigger("poll");
    }, getPollIntervalMs());
  };

  const handleVisibilityChange = () => {
    if (disposed) return;
    if (isHidden()) {
      clearPollTimer();
    } else {
      schedulePollIfNeeded();
    }
  };

  const syncSubscriptions = () => {
    const wantResume = !disposed && isEnabled() && isFocusEnabled();
    if (wantResume && !unsubResume) {
      unsubResume = subscribeResumeFn(() => {
        trigger("focus");
      });
    } else if (!wantResume && unsubResume) {
      unsubResume();
      unsubResume = null;
    }

    const wantVisibility = !disposed && isEnabled() && getPollIntervalMs() > 0;
    const doc = getDoc();
    if (wantVisibility && !visibilityAttached && doc) {
      doc.addEventListener("visibilitychange", handleVisibilityChange);
      visibilityAttached = true;
    } else if ((!wantVisibility || disposed) && visibilityAttached && doc) {
      doc.removeEventListener("visibilitychange", handleVisibilityChange);
      visibilityAttached = false;
    }
  };

  function trigger(reason: "focus" | "poll"): boolean {
    if (disposed || !isEnabled() || isHidden() || inFlight) return false;
    if (reason === "poll" && (getPollIntervalMs() <= 0 || !canPollMore())) {
      return false;
    }
    if (opts.shouldSkip?.()) {
      if (reason === "poll") {
        schedulePollIfNeeded();
      }
      return false;
    }

    const ts = now();
    if (reason === "focus" && ts - lastRunAt < getFocusCooldownMs()) {
      return false;
    }

    if (reason === "poll") {
      clearPollTimer();
      pollTicks += 1;
    }

    const reqGen = generation;
    inFlight = true;
    lastRunAt = ts;

    let task: Promise<unknown>;
    try {
      task = Promise.resolve(opts.onRevalidate());
    } catch (err) {
      task = Promise.reject(err);
    }

    void task
      .catch(() => undefined)
      .finally(() => {
        if (disposed || reqGen !== generation) return;
        inFlight = false;
        schedulePollIfNeeded();
      });

    return true;
  }

  function markFresh(): void {
    lastRunAt = now();
  }

  function update(nextOpts: AutoRevalidateControllerOptions): void {
    if (disposed) return;
    const scopeChanged = nextOpts.scopeKey !== opts.scopeKey;
    const prevEnabled = isEnabled();
    const prevPollIntervalMs = getPollIntervalMs();
    opts = { ...nextOpts };
    if (scopeChanged) {
      generation += 1;
      inFlight = false;
      lastRunAt = now();
      pollTicks = 0;
    }
    syncSubscriptions();
    if (scopeChanged || prevEnabled !== isEnabled() || prevPollIntervalMs !== getPollIntervalMs()) {
      schedulePollIfNeeded();
    }
  }

  function dispose(): void {
    if (disposed) return;
    disposed = true;
    generation += 1;
    inFlight = false;
    clearPollTimer();
    if (unsubResume) {
      unsubResume();
      unsubResume = null;
    }
    const doc = getDoc();
    if (visibilityAttached && doc) {
      doc.removeEventListener("visibilitychange", handleVisibilityChange);
      visibilityAttached = false;
    }
  }

  syncSubscriptions();
  schedulePollIfNeeded();

  return {
    markFresh,
    trigger,
    update,
    dispose,
  };
}

export function useAutoRevalidate(opts: AutoRevalidateControllerOptions): {
  markFresh: () => void;
} {
  const callbacksRef = useRef({
    shouldSkip: opts.shouldSkip,
    onRevalidate: opts.onRevalidate,
  });
  callbacksRef.current = {
    shouldSkip: opts.shouldSkip,
    onRevalidate: opts.onRevalidate,
  };

  const controllerRef = useRef<AutoRevalidateController | null>(null);
  const pendingFreshAtRef = useRef<number | null>(null);

  const stableShouldSkip = useCallback(() => callbacksRef.current.shouldSkip?.() ?? false, []);
  const stableOnRevalidate = useCallback(() => callbacksRef.current.onRevalidate(), []);

  useEffect(() => {
    const ctrl = createAutoRevalidateController({
      scopeKey: opts.scopeKey,
      enabled: opts.enabled,
      revalidateOnFocus: opts.revalidateOnFocus,
      focusCooldownMs: opts.focusCooldownMs,
      pollIntervalMs: opts.pollIntervalMs,
      maxPollTicks: opts.maxPollTicks,
      shouldSkip: stableShouldSkip,
      onRevalidate: stableOnRevalidate,
    });
    if (pendingFreshAtRef.current !== null && Date.now() - pendingFreshAtRef.current < 1_000) {
      ctrl.markFresh();
    }
    pendingFreshAtRef.current = null;
    controllerRef.current = ctrl;
    return () => {
      ctrl.dispose();
      if (controllerRef.current === ctrl) {
        controllerRef.current = null;
      }
    };
    // `scopeKey` owns controller lifecycle; dynamic options update in the effect below.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [opts.scopeKey, stableShouldSkip, stableOnRevalidate]);

  useEffect(() => {
    controllerRef.current?.update({
      scopeKey: opts.scopeKey,
      enabled: opts.enabled,
      revalidateOnFocus: opts.revalidateOnFocus,
      focusCooldownMs: opts.focusCooldownMs,
      pollIntervalMs: opts.pollIntervalMs,
      maxPollTicks: opts.maxPollTicks,
      shouldSkip: stableShouldSkip,
      onRevalidate: stableOnRevalidate,
    });
  }, [
    opts.scopeKey,
    opts.enabled,
    opts.revalidateOnFocus,
    opts.focusCooldownMs,
    opts.pollIntervalMs,
    opts.maxPollTicks,
    stableShouldSkip,
    stableOnRevalidate,
  ]);

  const markFresh = useCallback(() => {
    pendingFreshAtRef.current = Date.now();
    controllerRef.current?.markFresh();
  }, []);

  return { markFresh };
}
