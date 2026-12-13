import { displaySync } from '@kit.ArkGraphics2D';
import { FrameCallback, UIContext } from '@kit.ArkUI';
import { CoreNotificationDto } from './OrbitTypes';
import { orbitLogWarn } from './OrbitLogger';
import { OrbitPerfProbe } from './OrbitPerfProbe';

const FALLBACK_FRAME_MS: number = 16;
const BACKGROUND_COALESCE_MS: number = 250;
const HIGH_REFRESH_IDLE_TIMEOUT_MS: number = 600;
const FRAME_FLUSH_BUDGET_US: number = 4000;
const HIGH_REFRESH_RATE_RANGE: ExpectedFrameRateRange = {
  min: 60,
  max: 120,
  expected: 120
};

class OrbitSchedulerFrameCallback extends FrameCallback {
  private readonly onTrigger: () => void;

  constructor(onTrigger: () => void) {
    super();
    this.onTrigger = onTrigger;
  }

  onFrame(_frameTimeInNano: number): void {
    this.onTrigger();
  }
}

export interface OrbitEventFlushHandler {
  getSelectedHostId(): string;
  isStageScopeVisible(hostId: string, agentId: string): boolean;
  isGitScopeVisible(hostId: string, cwd: string): boolean;
  isTerminalScopeVisible(hostId: string, slot: number): boolean;
  onFleetDirty(): void;
  onBriefingDirty(): void;
  onSelectedHostDirty(hostId: string): void;
  onBackgroundHostDirty(hostId: string): void;
  onVisibleTimelineDirty(hostId: string, agentId: string): void;
  onBackgroundTimelineDirty(hostId: string, agentId: string): void;
  onVisibleGitDirty(hostId: string, cwd: string): void;
  onBackgroundGitDirty(hostId: string, cwd: string): void;
  onVisibleTerminalDirty(hostId: string, slot: number): void;
  onComposerDraftDirty?(hostId: string, scopeKey: string): void;
  onUiPreferencesDirty?(): void;
  onResync(): void;
}

/**
 * Pure Stage visibility predicate shared by `OrbitHarmonyStore` and unit tests (§3.3):
 * When the application is in the background (`isAppInBackground === true`), even the previously
 * selected conversation is NOT visible, so `timeline_changed` only marks it `dirty = true`
 * without fetching Stage deltas until the user returns to the foreground.
 */
export function isStageScopeVisibleForEvent(
  isAppInBackground: boolean,
  isNewSessionDraft: boolean,
  selectedHostId: string,
  selectedAgentId: string,
  hostId: string,
  agentId: string
): boolean {
  if (isAppInBackground || isNewSessionDraft) {
    return false;
  }
  return hostId.length > 0 &&
    agentId.length > 0 &&
    selectedHostId === hostId &&
    selectedAgentId === agentId;
}

/**
 * Single-frame event coalescer & precision dirty-bit router for Core notifications.
 * Uses `UIContext.postFrameCallback` so bursts of core events collapse into at most
 * one dispatch pass per vsync frame, routing strictly by visible scope.
 */
export class OrbitEventFrameScheduler {
  private dirtyFleet: boolean = false;
  private dirtyHosts: Set<string> = new Set<string>();
  private dirtyTimelines: Set<string> = new Set<string>();
  private dirtyGit: Set<string> = new Set<string>();
  private dirtyTerminals: Set<string> = new Set<string>();
  private dirtyComposerDrafts: Set<string> = new Set<string>();
  private dirtyUiPreferences: boolean = false;
  private dirtyBriefing: boolean = false;
  private flushScheduled: boolean = false;
  private resyncPending: boolean = false;
  private disposed: boolean = false;

  private readonly handler: OrbitEventFlushHandler;
  private uiContext: UIContext | null = null;
  private fallbackTimerId: number = -1;
  private backgroundMode: boolean = false;
  private flushToken: number = 0;
  private frameCallbackToken: number = 0;
  private readonly reusableFrameCallback: OrbitSchedulerFrameCallback;
  private streamDisplaySync: displaySync.DisplaySync | null = null;
  private streamDisplaySyncRunning: boolean = false;
  private highRefreshIdleTimerId: number = -1;
  private readonly onDisplaySyncFrame: (_info: displaySync.IntervalInfo) => void =
    (_info: displaySync.IntervalInfo): void => {};

  private pooledHosts: string[] | null = [];
  private pooledTimelines: string[] | null = [];
  private pooledGit: string[] | null = [];
  private pooledTerminals: string[] | null = [];
  private pooledDrafts: string[] | null = [];
  private activeDrainTarget: string[] | null = null;
  private readonly pushToDrainTarget: (item: string) => void;

  constructor(handler: OrbitEventFlushHandler) {
    this.handler = handler;
    this.reusableFrameCallback = new OrbitSchedulerFrameCallback((): void => {
      if (!this.disposed && this.frameCallbackToken === this.flushToken && this.flushScheduled) {
        this.flush();
      }
    });
    this.pushToDrainTarget = (item: string): void => {
      if (this.activeDrainTarget !== null) {
        this.activeDrainTarget.push(item);
      }
    };
  }

  public bindUIContext(ctx: UIContext | null): void {
    if (this.disposed) {
      this.uiContext = null;
      return;
    }
    const prev = this.uiContext;
    this.uiContext = ctx;
    if (prev === ctx || !this.flushScheduled) {
      return;
    }
    if (ctx === null) {
      this.stopHighRefreshRatePacing();
      if (this.fallbackTimerId === -1) {
        // Window destroyed while a vsync frame callback was queued; migrate to a timer so
        // `flushScheduled` can never remain permanently stranded.
        this.flushToken += 1;
        this.scheduleFallbackTimer(
          this.backgroundMode ? BACKGROUND_COALESCE_MS : FALLBACK_FRAME_MS
        );
      }
    } else if (!this.backgroundMode && this.fallbackTimerId === -1) {
      // Rebinding to a new window with a frame callback still pending on the old UIContext.
      this.flushToken += 1;
      this.postForegroundFrameOrFallback();
    }
  }

  /**
   * Switches between foreground vsync `postFrameCallback` coalescing and background timer-driven
   * dispatch. Uses a coarse background coalesce interval to avoid 62.5Hz idle wakeups, and
   * flushes pending background-coalesced events immediately upon returning to the foreground.
   */
  public setBackgroundMode(inBackground: boolean): void {
    if (this.disposed || this.backgroundMode === inBackground) {
      return;
    }
    this.backgroundMode = inBackground;
    if (inBackground) {
      this.stopHighRefreshRatePacing();
      if (this.flushScheduled) {
        this.flushToken += 1;
        this.scheduleFallbackTimer(BACKGROUND_COALESCE_MS);
      }
    } else if (this.flushScheduled) {
      this.flushNow();
    }
  }

  public isBackgroundMode(): boolean {
    return this.backgroundMode;
  }

  public enqueue(payloadJson: string): void {
    if (this.disposed || payloadJson.length === 0) {
      return;
    }
    try {
      const ev = JSON.parse(payloadJson) as CoreNotificationDto;
      if (ev.kind === 'resync_required') {
        this.requestResync();
        return;
      }
      if (ev.kind === 'fleet_changed') {
        this.dirtyFleet = true;
        this.dirtyBriefing = true;
        this.ensureScheduled();
        return;
      }
      if (ev.kind === 'host_changed') {
        const hostId = ev.host_id !== undefined ? ev.host_id : '';
        if (hostId.length > 0) {
          this.dirtyHosts.add(hostId);
          this.ensureScheduled();
        }
        return;
      }
      if (ev.kind === 'timeline_changed') {
        const hostId = ev.host_id !== undefined ? ev.host_id : '';
        const agentId = ev.agent_id !== undefined ? ev.agent_id : '';
        if (hostId.length > 0 && agentId.length > 0) {
          this.dirtyTimelines.add(`${hostId}::${agentId}`);
          this.ensureScheduled();
        }
        return;
      }
      if (ev.kind === 'git_changed') {
        const hostId = ev.host_id !== undefined ? ev.host_id : '';
        const cwd = ev.cwd !== undefined ? ev.cwd : '';
        if (hostId.length > 0) {
          this.dirtyGit.add(`${hostId}::${cwd}`);
          this.ensureScheduled();
        }
        return;
      }
      if (ev.kind === 'terminal_changed') {
        const hostId = ev.host_id !== undefined ? ev.host_id : '';
        const slot = (ev.slot !== undefined && ev.slot > 0) ? ev.slot : 1;
        if (hostId.length > 0) {
          this.dirtyTerminals.add(`${hostId}::${slot}`);
          this.ensureScheduled();
        }
        return;
      }
      if (ev.kind === 'composer_draft_changed') {
        const hostId = ev.host_id !== undefined ? ev.host_id : '';
        const scopeKey = ev.scope_key !== undefined ? ev.scope_key : '';
        if (hostId.length > 0 && scopeKey.length > 0) {
          this.dirtyComposerDrafts.add(`${hostId}::${scopeKey}`);
          this.ensureScheduled();
        }
        return;
      }
      if (ev.kind === 'ui_preferences_changed') {
        this.dirtyUiPreferences = true;
        this.ensureScheduled();
      }
    } catch (err) {
      orbitLogWarn('OrbitScheduler', 'Malformed core notification payload', err as Object);
    }
  }

  public requestResync(): void {
    if (this.disposed) {
      return;
    }
    this.resyncPending = true;
    this.dirtyFleet = true;
    this.dirtyBriefing = true;
    this.ensureScheduled();
  }

  public flushNow(): void {
    if (this.disposed) {
      return;
    }
    if (this.fallbackTimerId !== -1) {
      clearTimeout(this.fallbackTimerId);
      this.fallbackTimerId = -1;
    }
    this.flush(false);
  }

  private clearHighRefreshIdleTimer(): void {
    if (this.highRefreshIdleTimerId !== -1) {
      clearTimeout(this.highRefreshIdleTimerId);
      this.highRefreshIdleTimerId = -1;
    }
  }

  private stopHighRefreshRatePacing(): void {
    this.clearHighRefreshIdleTimer();
    if (
      this.streamDisplaySync !== null &&
      this.streamDisplaySyncRunning &&
      canIUse('SystemCapability.ArkUI.ArkUI.Full')
    ) {
      try {
        this.streamDisplaySync.stop();
      } catch (_err) {
        // Ignore teardown errors when window context is already detached.
      }
      this.streamDisplaySyncRunning = false;
    }
  }

  private boostHighRefreshRateForStreaming(): void {
    if (
      this.disposed ||
      this.backgroundMode ||
      this.uiContext === null ||
      !canIUse('SystemCapability.ArkUI.ArkUI.Full')
    ) {
      return;
    }
    this.clearHighRefreshIdleTimer();
    if (!this.streamDisplaySyncRunning) {
      try {
        if (this.streamDisplaySync === null) {
          const ds = displaySync.create();
          ds.setExpectedFrameRateRange(HIGH_REFRESH_RATE_RANGE);
          ds.on('frame', this.onDisplaySyncFrame);
          this.streamDisplaySync = ds;
        }
        const activeDs = this.streamDisplaySync;
        this.uiContext.runScopedTask((): void => {
          activeDs.start();
        });
        this.streamDisplaySyncRunning = true;
      } catch (_err) {
        this.streamDisplaySyncRunning = false;
      }
    }
    this.highRefreshIdleTimerId = setTimeout((): void => {
      this.highRefreshIdleTimerId = -1;
      this.stopHighRefreshRatePacing();
    }, HIGH_REFRESH_IDLE_TIMEOUT_MS);
  }

  public dispose(): void {
    this.disposed = true;
    this.flushToken += 1;
    this.stopHighRefreshRatePacing();
    if (this.streamDisplaySync !== null) {
      if (canIUse('SystemCapability.ArkUI.ArkUI.Full')) {
        try {
          this.streamDisplaySync.off('frame', this.onDisplaySyncFrame);
        } catch (_err) {
          // Best-effort cleanup.
        }
      }
      this.streamDisplaySync = null;
    }
    this.uiContext = null;
    if (this.fallbackTimerId !== -1) {
      clearTimeout(this.fallbackTimerId);
      this.fallbackTimerId = -1;
    }
    this.flushScheduled = false;
    this.resyncPending = false;
    this.dirtyFleet = false;
    this.dirtyBriefing = false;
    this.dirtyHosts.clear();
    this.dirtyTimelines.clear();
    this.dirtyGit.clear();
    this.dirtyTerminals.clear();
    this.dirtyComposerDrafts.clear();
    this.dirtyUiPreferences = false;
  }

  private scheduleFallbackTimer(delayMs: number): void {
    if (this.fallbackTimerId !== -1) {
      clearTimeout(this.fallbackTimerId);
      this.fallbackTimerId = -1;
    }
    const token = this.flushToken;
    this.fallbackTimerId = setTimeout((): void => {
      this.fallbackTimerId = -1;
      if (!this.disposed && token === this.flushToken && this.flushScheduled) {
        this.flush();
      }
    }, delayMs);
  }

  private postForegroundFrameOrFallback(): void {
    if (this.uiContext !== null) {
      try {
        this.frameCallbackToken = this.flushToken;
        this.uiContext.postFrameCallback(this.reusableFrameCallback);
        return;
      } catch (err) {
        orbitLogWarn('OrbitScheduler', 'postFrameCallback failed; falling back to timer', err as Object);
      }
    }
    this.scheduleFallbackTimer(FALLBACK_FRAME_MS);
  }

  private ensureScheduled(): void {
    if (this.disposed || this.flushScheduled) {
      return;
    }
    this.flushScheduled = true;
    this.flushToken += 1;

    if (!this.backgroundMode && this.uiContext !== null) {
      this.postForegroundFrameOrFallback();
      return;
    }

    this.scheduleFallbackTimer(
      this.backgroundMode ? BACKGROUND_COALESCE_MS : FALLBACK_FRAME_MS
    );
  }

  private drainSetInto(set: Set<string>, out: string[]): void {
    this.activeDrainTarget = out;
    try {
      set.forEach(this.pushToDrainTarget);
    } finally {
      this.activeDrainTarget = null;
    }
    set.clear();
  }

  private flush(enforceFrameBudget: boolean = true): void {
    if (this.disposed) {
      return;
    }
    if (this.fallbackTimerId !== -1) {
      clearTimeout(this.fallbackTimerId);
      this.fallbackTimerId = -1;
    }
    this.flushScheduled = false;
    this.flushToken += 1;

    const doResync = this.resyncPending;
    const doFleet = this.dirtyFleet;
    const doBriefing = this.dirtyBriefing;
    const doUiPrefs = this.dirtyUiPreferences;
    const hasHosts = this.dirtyHosts.size > 0;
    const hasTimelines = this.dirtyTimelines.size > 0;
    const hasGit = this.dirtyGit.size > 0;
    const hasTerminals = this.dirtyTerminals.size > 0;
    const hasDrafts = this.dirtyComposerDrafts.size > 0;

    if (
      !doResync &&
      !doFleet &&
      !doBriefing &&
      !doUiPrefs &&
      !hasHosts &&
      !hasTimelines &&
      !hasGit &&
      !hasTerminals &&
      !hasDrafts
    ) {
      return;
    }

    this.resyncPending = false;
    this.dirtyFleet = false;
    this.dirtyBriefing = false;
    this.dirtyUiPreferences = false;

    let hostsToFlush: string[] | null = null;
    if (hasHosts) {
      if (this.pooledHosts !== null) {
        hostsToFlush = this.pooledHosts;
        this.pooledHosts = null;
      } else {
        hostsToFlush = [];
      }
      this.drainSetInto(this.dirtyHosts, hostsToFlush);
    }
    let timelinesToFlush: string[] | null = null;
    if (hasTimelines) {
      if (this.pooledTimelines !== null) {
        timelinesToFlush = this.pooledTimelines;
        this.pooledTimelines = null;
      } else {
        timelinesToFlush = [];
      }
      this.drainSetInto(this.dirtyTimelines, timelinesToFlush);
    }
    let gitToFlush: string[] | null = null;
    if (hasGit) {
      if (this.pooledGit !== null) {
        gitToFlush = this.pooledGit;
        this.pooledGit = null;
      } else {
        gitToFlush = [];
      }
      this.drainSetInto(this.dirtyGit, gitToFlush);
    }
    let terminalsToFlush: string[] | null = null;
    if (hasTerminals) {
      if (this.pooledTerminals !== null) {
        terminalsToFlush = this.pooledTerminals;
        this.pooledTerminals = null;
      } else {
        terminalsToFlush = [];
      }
      this.drainSetInto(this.dirtyTerminals, terminalsToFlush);
    }
    let draftsToFlush: string[] | null = null;
    if (hasDrafts) {
      if (this.pooledDrafts !== null) {
        draftsToFlush = this.pooledDrafts;
        this.pooledDrafts = null;
      } else {
        draftsToFlush = [];
      }
      this.drainSetInto(this.dirtyComposerDrafts, draftsToFlush);
    }

    const startUs = OrbitPerfProbe.rawMonotonicNowUs();
    let deferredLowPriority = false;
    const isOverFrameBudget = (): boolean => {
      return (
        enforceFrameBudget &&
        !this.backgroundMode &&
        (OrbitPerfProbe.rawMonotonicNowUs() - startUs) >= FRAME_FLUSH_BUDGET_US
      );
    };
    try {
      if (doResync) {
        this.handler.onResync();
        return;
      }

      // Priority 1: Visible active Stage timelines & visible PTY terminals (latency-critical at 120Hz).
      let hadVisibleStreamFlush = false;
      if (timelinesToFlush !== null) {
        for (let i = 0; i < timelinesToFlush.length; i++) {
          const composite = timelinesToFlush[i];
          const sep = composite.indexOf('::');
          const hostId = sep < 0 ? composite : composite.substring(0, sep);
          const agentId = sep < 0 ? '' : composite.substring(sep + 2);
          if (this.handler.isStageScopeVisible(hostId, agentId)) {
            this.handler.onVisibleTimelineDirty(hostId, agentId);
            hadVisibleStreamFlush = true;
          } else if (isOverFrameBudget()) {
            this.dirtyTimelines.add(composite);
            deferredLowPriority = true;
          } else {
            this.handler.onBackgroundTimelineDirty(hostId, agentId);
          }
        }
      }

      if (terminalsToFlush !== null) {
        for (let i = 0; i < terminalsToFlush.length; i++) {
          const composite = terminalsToFlush[i];
          const sep = composite.indexOf('::');
          const hostId = sep < 0 ? composite : composite.substring(0, sep);
          const slotStr = sep < 0 ? '' : composite.substring(sep + 2);
          const slot = Number.parseInt(slotStr, 10);
          const normalizedSlot = Number.isFinite(slot) && slot > 0 ? slot : 1;
          if (this.handler.isTerminalScopeVisible(hostId, normalizedSlot)) {
            this.handler.onVisibleTerminalDirty(hostId, normalizedSlot);
            hadVisibleStreamFlush = true;
          }
        }
      }

      if (hadVisibleStreamFlush) {
        this.boostHighRefreshRateForStreaming();
      }

      // Priority 2: Fleet, Briefing, Hosts, Git, UI prefs & Drafts (defer cleanly when >4ms frame budget used).
      if (doFleet) {
        if (hadVisibleStreamFlush && isOverFrameBudget()) {
          this.dirtyFleet = true;
          deferredLowPriority = true;
        } else {
          this.handler.onFleetDirty();
        }
      }
      if (doBriefing) {
        if (hadVisibleStreamFlush && isOverFrameBudget()) {
          this.dirtyBriefing = true;
          deferredLowPriority = true;
        } else {
          this.handler.onBriefingDirty();
        }
      }

      if (hostsToFlush !== null) {
        const selectedHostId = this.handler.getSelectedHostId();
        for (let i = 0; i < hostsToFlush.length; i++) {
          const hostId = hostsToFlush[i];
          if (hostId === selectedHostId && selectedHostId.length > 0) {
            this.handler.onSelectedHostDirty(hostId);
          } else if (isOverFrameBudget()) {
            this.dirtyHosts.add(hostId);
            deferredLowPriority = true;
          } else {
            this.handler.onBackgroundHostDirty(hostId);
          }
        }
      }

      if (gitToFlush !== null) {
        for (let i = 0; i < gitToFlush.length; i++) {
          const composite = gitToFlush[i];
          const sep = composite.indexOf('::');
          const hostId = sep < 0 ? composite : composite.substring(0, sep);
          const cwd = sep < 0 ? '' : composite.substring(sep + 2);
          if (this.handler.isGitScopeVisible(hostId, cwd)) {
            this.handler.onVisibleGitDirty(hostId, cwd);
          } else if (isOverFrameBudget()) {
            this.dirtyGit.add(composite);
            deferredLowPriority = true;
          } else {
            this.handler.onBackgroundGitDirty(hostId, cwd);
          }
        }
      }

      if (doUiPrefs && this.handler.onUiPreferencesDirty !== undefined) {
        if (isOverFrameBudget()) {
          this.dirtyUiPreferences = true;
          deferredLowPriority = true;
        } else {
          this.handler.onUiPreferencesDirty();
        }
      }
      if (draftsToFlush !== null && this.handler.onComposerDraftDirty !== undefined) {
        for (let i = 0; i < draftsToFlush.length; i++) {
          const composite = draftsToFlush[i];
          if (isOverFrameBudget()) {
            this.dirtyComposerDrafts.add(composite);
            deferredLowPriority = true;
            continue;
          }
          const sep = composite.indexOf('::');
          const hostId = sep < 0 ? composite : composite.substring(0, sep);
          const scopeKey = sep < 0 ? '' : composite.substring(sep + 2);
          if (hostId.length > 0 && scopeKey.length > 0) {
            this.handler.onComposerDraftDirty(hostId, scopeKey);
          }
        }
      }
    } finally {
      if (hostsToFlush !== null) {
        hostsToFlush.length = 0;
        if (this.pooledHosts === null) {
          this.pooledHosts = hostsToFlush;
        }
      }
      if (timelinesToFlush !== null) {
        timelinesToFlush.length = 0;
        if (this.pooledTimelines === null) {
          this.pooledTimelines = timelinesToFlush;
        }
      }
      if (gitToFlush !== null) {
        gitToFlush.length = 0;
        if (this.pooledGit === null) {
          this.pooledGit = gitToFlush;
        }
      }
      if (terminalsToFlush !== null) {
        terminalsToFlush.length = 0;
        if (this.pooledTerminals === null) {
          this.pooledTerminals = terminalsToFlush;
        }
      }
      if (draftsToFlush !== null) {
        draftsToFlush.length = 0;
        if (this.pooledDrafts === null) {
          this.pooledDrafts = draftsToFlush;
        }
      }
      if (OrbitPerfProbe.isEnabled()) {
        OrbitPerfProbe.tick('scheduler.flush', Math.max(0, OrbitPerfProbe.rawMonotonicNowUs() - startUs));
      }
      if (deferredLowPriority && !this.disposed) {
        this.ensureScheduled();
      }
    }
  }
}
