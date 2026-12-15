/**
 * Unified auto-revalidation controller and app-resume bus for Orbit HarmonyOS.
 *
 * Replaces manual pull-to-refresh across settings, overlays, and workspace
 * panels with automatic focus/visibility and bounded periodic revalidation.
 */
import { orbitLogWarn } from './OrbitLogger';

export type OrbitAutoRevalidateReason = 'focus' | 'poll';

export interface OrbitAppResumeListener {
  onForeground: () => void;
  onBackground?: () => void;
}

export interface OrbitAppResumeBus {
  subscribe: (listener: () => void) => () => void;
  subscribeLifecycle: (listener: OrbitAppResumeListener) => () => void;
  notifyForeground: () => void;
  notifyBackground: () => void;
  isInBackground: () => boolean;
  listenerCount: () => number;
}

class OrbitAppResumeBusImpl implements OrbitAppResumeBus {
  private nextId: number = 1;
  private listeners: Map<number, OrbitAppResumeListener> = new Map<number, OrbitAppResumeListener>();
  private inBackground: boolean = false;

  public subscribe(listener: () => void): () => void {
    const id = this.nextId++;
    this.listeners.set(id, { onForeground: listener });
    return (): void => {
      this.listeners.delete(id);
    };
  }

  public subscribeLifecycle(listener: OrbitAppResumeListener): () => void {
    const id = this.nextId++;
    this.listeners.set(id, listener);
    return (): void => {
      this.listeners.delete(id);
    };
  }

  public notifyForeground(): void {
    this.inBackground = false;
    const snapshot = Array.from(this.listeners.values());
    for (let i = 0; i < snapshot.length; i++) {
      try {
        snapshot[i].onForeground();
      } catch (err) {
        orbitLogWarn('OrbitAutoRevalidate', 'resume listener onForeground failed', err as Object);
      }
    }
  }

  public notifyBackground(): void {
    this.inBackground = true;
    const snapshot = Array.from(this.listeners.values());
    for (let i = 0; i < snapshot.length; i++) {
      const cb = snapshot[i].onBackground;
      if (cb !== undefined) {
        try {
          cb();
        } catch (err) {
          orbitLogWarn('OrbitAutoRevalidate', 'resume listener onBackground failed', err as Object);
        }
      }
    }
  }

  public isInBackground(): boolean {
    return this.inBackground;
  }

  public listenerCount(): number {
    return this.listeners.size;
  }
}

export function createOrbitAppResumeBus(): OrbitAppResumeBus {
  return new OrbitAppResumeBusImpl();
}

const defaultAppResumeBus: OrbitAppResumeBus = createOrbitAppResumeBus();

export function subscribeOrbitAppResume(listener: () => void): () => void {
  return defaultAppResumeBus.subscribe(listener);
}

export function subscribeOrbitAppLifecycle(listener: OrbitAppResumeListener): () => void {
  return defaultAppResumeBus.subscribeLifecycle(listener);
}

export function notifyOrbitAppForeground(): void {
  defaultAppResumeBus.notifyForeground();
}

export function notifyOrbitAppBackground(): void {
  defaultAppResumeBus.notifyBackground();
}

export function isOrbitAppInBackground(): boolean {
  return defaultAppResumeBus.isInBackground();
}

export function shouldRunWithTtl(
  lastCompletedAtMs: number | null | undefined,
  ttlMs: number,
  nowMs: number = Date.now()
): boolean {
  if (lastCompletedAtMs === null || lastCompletedAtMs === undefined || !Number.isFinite(lastCompletedAtMs)) {
    return true;
  }
  if (ttlMs <= 0) {
    return true;
  }
  return nowMs - lastCompletedAtMs >= ttlMs;
}

export interface OrbitAutoRevalidateOptions {
  /** Logical target identity; changing it resets freshness and increments generation. */
  scopeKey: string;
  /** Whether revalidation is active when visible. Default: true. */
  enabled?: boolean;
  /** Whether becoming visible / returning to foreground triggers focus revalidation. Default: true. */
  revalidateOnFocus?: boolean;
  /** Minimum interval between focus triggers for the same scope. Default: 10000 ms. */
  focusCooldownMs?: number;
  /** Polling interval while visible and foregrounded; undefined disables polling. */
  pollIntervalMs?: number;
  /** Optional cap on consecutive poll ticks per visibility/scope session. */
  maxPollTicks?: number;
  /** Skip callback when true (e.g., modal/editor active or target unselected). */
  shouldSkip?: () => boolean;
  /** Actual async/sync revalidation work. */
  onRevalidate: (reason: OrbitAutoRevalidateReason) => Promise<void> | void;
}

export interface OrbitAutoRevalidatePatch {
  scopeKey?: string;
  enabled?: boolean;
  revalidateOnFocus?: boolean;
  focusCooldownMs?: number;
  pollIntervalMs?: number;
  maxPollTicks?: number;
  shouldSkip?: () => boolean;
  onRevalidate?: (reason: OrbitAutoRevalidateReason) => Promise<void> | void;
}

export interface OrbitAutoRevalidateDeps {
  resumeBus?: OrbitAppResumeBus;
  now?: () => number;
  setIntervalFn?: (cb: () => void, ms: number) => number;
  clearIntervalFn?: (timerId: number) => void;
}

export interface OrbitAutoRevalidateController {
  readonly scopeKey: string;
  readonly isVisible: boolean;
  readonly inFlight: boolean;
  trigger(reason: OrbitAutoRevalidateReason): Promise<void>;
  setVisible(visible: boolean): void;
  markFresh(): void;
  update(next: OrbitAutoRevalidatePatch): void;
  dispose(): void;
}

const DEFAULT_FOCUS_COOLDOWN_MS = 10_000;

class OrbitAutoRevalidateControllerImpl implements OrbitAutoRevalidateController {
  private readonly resumeBus: OrbitAppResumeBus;
  private readonly now: () => number;
  private readonly setIntervalFn: (cb: () => void, ms: number) => number;
  private readonly clearIntervalFn: (timerId: number) => void;
  private readonly unsubscribeLifecycle: () => void;

  private opts: OrbitAutoRevalidateOptions;
  private visibleState: boolean = false;
  private disposedState: boolean = false;
  private inFlightGeneration: number | null = null;
  private generation: number = 0;
  private lastCompletedAtMs: number | undefined = undefined;
  private pollTicks: number = 0;
  private pollTimerId: number | null = null;
  private activePollIntervalMs: number | undefined = undefined;
  private activeMaxPollTicks: number | undefined = undefined;

  constructor(initialOptions: OrbitAutoRevalidateOptions, deps: OrbitAutoRevalidateDeps = {}) {
    this.resumeBus = deps.resumeBus ?? defaultAppResumeBus;
    this.now = deps.now ?? ((): number => Date.now());
    this.setIntervalFn = deps.setIntervalFn ?? ((cb: () => void, ms: number): number => setInterval(cb, ms));
    this.clearIntervalFn = deps.clearIntervalFn ?? ((timerId: number): void => clearInterval(timerId));

    this.opts = {
      scopeKey: initialOptions.scopeKey,
      enabled: initialOptions.enabled ?? true,
      revalidateOnFocus: initialOptions.revalidateOnFocus ?? true,
      focusCooldownMs: initialOptions.focusCooldownMs ?? DEFAULT_FOCUS_COOLDOWN_MS,
      pollIntervalMs: initialOptions.pollIntervalMs,
      maxPollTicks: initialOptions.maxPollTicks,
      shouldSkip: initialOptions.shouldSkip,
      onRevalidate: initialOptions.onRevalidate
    };

    this.unsubscribeLifecycle = this.resumeBus.subscribeLifecycle({
      onForeground: (): void => {
        if (this.disposedState) {
          return;
        }
        this.startOrSyncPolling();
        if (this.visibleState && (this.opts.revalidateOnFocus ?? true)) {
          void this.trigger('focus');
        }
      },
      onBackground: (): void => {
        this.stopPolling();
      }
    });
  }

  public get scopeKey(): string {
    return this.opts.scopeKey;
  }

  public get isVisible(): boolean {
    return this.visibleState;
  }

  public get inFlight(): boolean {
    return this.inFlightGeneration === this.generation;
  }

  private stopPolling(): void {
    if (this.pollTimerId !== null) {
      this.clearIntervalFn(this.pollTimerId);
      this.pollTimerId = null;
    }
    this.activePollIntervalMs = undefined;
    this.activeMaxPollTicks = undefined;
  }

  private canRun(): boolean {
    if (this.disposedState) {
      return false;
    }
    if (this.opts.enabled === false) {
      return false;
    }
    if (!this.visibleState || this.resumeBus.isInBackground()) {
      return false;
    }
    if (this.opts.shouldSkip !== undefined && this.opts.shouldSkip()) {
      return false;
    }
    return true;
  }

  public async trigger(reason: OrbitAutoRevalidateReason): Promise<void> {
    if (!this.canRun() || this.inFlightGeneration === this.generation) {
      return;
    }
    if (reason === 'focus') {
      const cooldown = this.opts.focusCooldownMs ?? DEFAULT_FOCUS_COOLDOWN_MS;
      if (!shouldRunWithTtl(this.lastCompletedAtMs, cooldown, this.now())) {
        return;
      }
    }

    const runGen = this.generation;
    this.inFlightGeneration = runGen;
    try {
      await this.opts.onRevalidate(reason);
      if (!this.disposedState && runGen === this.generation) {
        this.lastCompletedAtMs = this.now();
      }
    } catch (err) {
      orbitLogWarn('OrbitAutoRevalidate', `onRevalidate(${reason}) failed`, err as Object);
    } finally {
      if (this.inFlightGeneration === runGen) {
        this.inFlightGeneration = null;
      }
    }
  }

  private startOrSyncPolling(): void {
    const intervalMs = this.opts.pollIntervalMs;
    const maxTicks = this.opts.maxPollTicks;
    if (this.disposedState || this.opts.enabled === false || !this.visibleState || this.resumeBus.isInBackground()) {
      this.stopPolling();
      return;
    }
    if (intervalMs === undefined || intervalMs <= 0) {
      this.stopPolling();
      return;
    }
    if (this.pollTimerId !== null && this.activePollIntervalMs === intervalMs && this.activeMaxPollTicks === maxTicks) {
      return;
    }
    this.stopPolling();
    this.pollTicks = 0;
    this.activePollIntervalMs = intervalMs;
    this.activeMaxPollTicks = maxTicks;
    this.pollTimerId = this.setIntervalFn((): void => {
      if (this.disposedState || this.opts.enabled === false || !this.visibleState || this.resumeBus.isInBackground()) {
        return;
      }
      if (maxTicks !== undefined && maxTicks > 0 && this.pollTicks >= maxTicks) {
        this.stopPolling();
        return;
      }
      this.pollTicks += 1;
      void this.trigger('poll');
    }, intervalMs);
  }

  public setVisible(nextVisible: boolean): void {
    if (this.disposedState || this.visibleState === nextVisible) {
      return;
    }
    this.visibleState = nextVisible;
    if (!this.visibleState) {
      this.stopPolling();
      return;
    }
    this.pollTicks = 0;
    this.startOrSyncPolling();
    if (this.opts.revalidateOnFocus ?? true) {
      void this.trigger('focus');
    }
  }

  public markFresh(): void {
    this.lastCompletedAtMs = this.now();
  }

  public update(next: OrbitAutoRevalidatePatch): void {
    if (this.disposedState) {
      return;
    }
    const nextScope = next.scopeKey !== undefined ? next.scopeKey : this.opts.scopeKey;
    const scopeChanged = nextScope !== this.opts.scopeKey;
    this.opts = {
      scopeKey: nextScope,
      enabled: next.enabled !== undefined ? next.enabled : this.opts.enabled,
      revalidateOnFocus: next.revalidateOnFocus !== undefined ? next.revalidateOnFocus : this.opts.revalidateOnFocus,
      focusCooldownMs: next.focusCooldownMs !== undefined ? next.focusCooldownMs : this.opts.focusCooldownMs,
      pollIntervalMs: next.pollIntervalMs !== undefined ? next.pollIntervalMs : this.opts.pollIntervalMs,
      maxPollTicks: next.maxPollTicks !== undefined ? next.maxPollTicks : this.opts.maxPollTicks,
      shouldSkip: next.shouldSkip !== undefined ? next.shouldSkip : this.opts.shouldSkip,
      onRevalidate: next.onRevalidate !== undefined ? next.onRevalidate : this.opts.onRevalidate
    };

    if (scopeChanged) {
      this.generation += 1;
      this.lastCompletedAtMs = undefined;
      this.pollTicks = 0;
    }

    this.startOrSyncPolling();
    if (scopeChanged && this.visibleState && (this.opts.revalidateOnFocus ?? true)) {
      void this.trigger('focus');
    }
  }

  public dispose(): void {
    if (this.disposedState) {
      return;
    }
    this.disposedState = true;
    this.visibleState = false;
    this.stopPolling();
    this.unsubscribeLifecycle();
  }
}

export function createOrbitAutoRevalidateController(
  initialOptions: OrbitAutoRevalidateOptions,
  deps: OrbitAutoRevalidateDeps = {}
): OrbitAutoRevalidateController {
  return new OrbitAutoRevalidateControllerImpl(initialOptions, deps);
}
