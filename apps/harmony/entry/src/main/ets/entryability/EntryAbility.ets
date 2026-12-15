import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { accessibility } from '@kit.AccessibilityKit';
import { curves, display, FrameCallback, KeyboardAvoidMode, ThemeControl, window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { fileIo } from '@kit.CoreFileKit';
import { connection } from '@kit.NetworkKit';
import { initPromptImageDiskCache } from '../components/stage/OrbitPromptImageCache';
import { clearStageHostContext } from '../components/stage/RichMarkdownView';
import { parseOrbitOpenDeepLink } from '../model/OrbitDeepLink';
import { OrbitHarmonyStore } from '../model/OrbitHarmonyStore';
import { OrbitHuksMasterKey, OrbitMasterKeyResult } from '../model/OrbitHuksMasterKey';
import { orbitLogError, orbitLogInfo, orbitLogWarn } from '../model/OrbitLogger';
import { OrbitPerfProbe } from '../model/OrbitPerfProbe';
import {
  orbitApplyWindowSystemBars,
  orbitBindThemeApplicationContext,
  orbitBindThemeWindow,
  orbitMarkThemeWindowContentLoaded,
  resetCachedWindowDensityPx
} from '../model/OrbitWindowTheme';
import { ORBIT_DEFAULT_THEME, OrbitTokens } from '../theme/OrbitTokens';

class OrbitFirstFrameCallback extends FrameCallback {
  private readonly onFirstFrame: () => void;
  private fired: boolean = false;

  constructor(onFirstFrame: () => void) {
    super();
    this.onFirstFrame = onFirstFrame;
  }

  onFrame(_frameTimeInNano: number): void {
    if (this.fired) {
      return;
    }
    this.fired = true;
    this.onFirstFrame();
  }
}

interface OrbitEdgeInsetsPx {
  top: number;
  bottom: number;
  left: number;
  right: number;
}

interface OrbitPushExtraPayload {
  deep_link?: string;
  orbit_open_uri?: string;
  host_id?: string;
  orbit_host_id?: string;
  agent_id?: string;
  orbit_agent_id?: string;
  event_kind?: string;
  request_id?: string;
  orbit_request_id?: string;
  seq?: string | number;
  orbit_target_seq?: string | number;
}

function zeroInsets(): OrbitEdgeInsetsPx {
  return { top: 0, bottom: 0, left: 0, right: 0 };
}

function mergeInsets(a: OrbitEdgeInsetsPx, b: OrbitEdgeInsetsPx): OrbitEdgeInsetsPx {
  return {
    top: Math.max(a.top, b.top),
    bottom: Math.max(a.bottom, b.bottom),
    left: Math.max(a.left, b.left),
    right: Math.max(a.right, b.right)
  };
}

function extractAvoidInsetsPx(
  area: window.AvoidArea,
  screenWidthPx: number,
  screenHeightPx: number
): OrbitEdgeInsetsPx {
  let bottomPx: number = 0;
  if (area.bottomRect.height > 0) {
    bottomPx = area.bottomRect.height;
    if (screenHeightPx > 0 && area.bottomRect.top > 0) {
      const fromBottom = screenHeightPx - area.bottomRect.top;
      if (fromBottom > bottomPx && fromBottom <= Math.round(screenHeightPx * 0.35)) {
        bottomPx = fromBottom;
      }
    }
  }
  let rightPx: number = 0;
  if (area.rightRect.width > 0) {
    rightPx = area.rightRect.width;
    if (screenWidthPx > 0 && area.rightRect.left > 0) {
      const fromRight = screenWidthPx - area.rightRect.left;
      if (fromRight > rightPx && fromRight <= Math.round(screenWidthPx * 0.35)) {
        rightPx = fromRight;
      }
    }
  }
  return {
    top: area.topRect.height > 0 ? area.topRect.top + area.topRect.height : 0,
    bottom: bottomPx,
    left: area.leftRect.width > 0 ? area.leftRect.left + area.leftRect.width : 0,
    right: rightPx
  };
}

function resolveKeyboardAvoidAreaHeightPx(
  area: window.AvoidArea,
  windowHeightPx: number
): number {
  const rect = area.bottomRect;
  if (rect.height <= 0) {
    return 0;
  }
  if (windowHeightPx <= 0) {
    return rect.height;
  }
  const raw = rect.top > 0 && rect.top < windowHeightPx
    ? Math.max(rect.height, windowHeightPx - rect.top)
    : rect.height;
  return Math.min(raw, Math.round(windowHeightPx * 0.78));
}

function resolveKeyboardAnimateParam(
  info: window.KeyboardInfo | null,
  reducedMotion: boolean
): AnimateParam | null {
  if (reducedMotion) {
    return null;
  }
  const cfg = info !== null ? info.config : undefined;
  if (cfg !== undefined) {
    const p = cfg.param;
    if (
      cfg.curve === window.WindowAnimationCurve.INTERPOLATION_SPRING &&
      p !== undefined &&
      p.length >= 4 &&
      p[1] > 0 &&
      p[2] > 0 &&
      p[3] > 0
    ) {
      return {
        curve: curves.interpolatingSpring(p[0], p[1], p[2], p[3])
      };
    }
    if (
      cfg.curve === window.WindowAnimationCurve.CUBIC_BEZIER &&
      p !== undefined &&
      p.length >= 4
    ) {
      return {
        duration: cfg.duration !== undefined && cfg.duration > 0 ? cfg.duration : 260,
        curve: curves.cubicBezierCurve(p[0], p[1], p[2], p[3])
      };
    }
    if (cfg.curve === window.WindowAnimationCurve.LINEAR && cfg.duration !== undefined && cfg.duration > 0) {
      return {
        duration: cfg.duration,
        curve: Curve.Linear
      };
    }
  }
  // Native HarmonyOS IME spring fallback (critically damped ~260ms, smooth on both rise & fall)
  return {
    curve: curves.interpolatingSpring(0, 1, 228, 30)
  };
}

function resolveKeyboardEndHeightPx(
  info: window.KeyboardInfo,
  windowTopPx: number,
  windowHeightPx: number
): number {
  const rect = info.endRect;
  if (rect.height <= 0) {
    return 0;
  }
  if (windowHeightPx <= 0) {
    return rect.height;
  }
  const winBottom = windowTopPx + windowHeightPx;
  const kbBottom = rect.top + rect.height;
  // Floating IME sits well above the bottom edge of the window and should not push docked
  // chrome off-screen (matches HarmonyOS TYPE_KEYBOARD avoidArea = 0 for floating keyboards).
  const floatingMarginPx = Math.max(96, Math.round(windowHeightPx * 0.12));
  if (rect.top > 0 && kbBottom < winBottom - floatingMarginPx) {
    return 0;
  }
  let raw = rect.height;
  if (rect.top > 0 || windowTopPx > 0) {
    const overlapTop = Math.max(windowTopPx, rect.top);
    const overlapBottom = Math.min(winBottom, kbBottom);
    if (overlapBottom <= overlapTop) {
      return 0;
    }
    raw = Math.max(overlapBottom - overlapTop, winBottom - overlapTop);
  }
  return Math.min(raw, Math.round(windowHeightPx * 0.78));
}

function mapFoldStatusToSlug(status: display.FoldStatus): string {
  if (
    status === display.FoldStatus.FOLD_STATUS_EXPANDED ||
    status === display.FoldStatus.FOLD_STATUS_EXPANDED_WITH_SECOND_EXPANDED
  ) {
    return 'expanded';
  }
  if (
    status === display.FoldStatus.FOLD_STATUS_HALF_FOLDED ||
    status === display.FoldStatus.FOLD_STATUS_EXPANDED_WITH_SECOND_HALF_FOLDED
  ) {
    return 'half_folded';
  }
  if (status === display.FoldStatus.FOLD_STATUS_FOLDED) {
    return 'folded';
  }
  return 'unknown';
}

function mapWindowStatusToSlug(status: window.WindowStatusType): string {
  if (status === window.WindowStatusType.FULL_SCREEN) {
    return 'fullscreen';
  }
  if (status === window.WindowStatusType.MAXIMIZE) {
    return 'maximize';
  }
  if (status === window.WindowStatusType.SPLIT_SCREEN) {
    return 'split_screen';
  }
  if (status === window.WindowStatusType.FLOATING) {
    return 'floating';
  }
  if (status === window.WindowStatusType.MINIMIZE) {
    return 'minimize';
  }
  return 'default';
}

function readParamString(params: Record<string, Object> | undefined, key: string): string {
  if (params === undefined) {
    return '';
  }
  const raw = params[key];
  if (typeof raw === 'string') {
    return raw.trim();
  }
  return '';
}

export default class EntryAbility extends UIAbility {
  private netConn: connection.NetConnection | null = null;
  private readonly activeNetIds: Set<number> = new Set<number>();
  private mainWin: window.Window | null = null;
  private lastBearerSig: string = '';
  private lastNetworkIsCellular: boolean = false;
  private systemInsets: OrbitEdgeInsetsPx = zeroInsets();
  private navIndicatorInsets: OrbitEdgeInsetsPx = zeroInsets();
  private cutoutInsets: OrbitEdgeInsetsPx = zeroInsets();
  private floatNavInsets: OrbitEdgeInsetsPx = zeroInsets();
  private keyboardVp: number = 0;
  private lastWillHideAtMs: number = 0;

  private avoidAreaHandler: ((opts: window.AvoidAreaOptions) => void) | null = null;
  private keyboardWillShowHandler: ((info: window.KeyboardInfo) => void) | null = null;
  private keyboardWillHideHandler: ((info: window.KeyboardInfo) => void) | null = null;
  private windowSizeHandler: ((size: window.Size) => void) | null = null;
  private windowStatusHandler: ((status: window.WindowStatusType) => void) | null = null;
  private titleButtonRectHandler: ((rect: window.TitleButtonRect) => void) | null = null;
  private foldStatusHandler: ((status: display.FoldStatus) => void) | null = null;
  private animationReduceHandler: ((state: boolean) => void) | null = null;
  private coldLoadContentMarked: boolean = false;
  private coldFirstFrameMarked: boolean = false;
  private suspendDelayId: number = -1;

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    OrbitPerfProbe.mark('cold.create_start');
    const store = OrbitHarmonyStore.getInstance();
    try {
      store.bindContext(this.context);
      const appCtx = this.context.getApplicationContext();
      orbitBindThemeApplicationContext(appCtx);
      store.bindApplicationContext(appCtx);
      const mode = this.context.config?.colorMode;
      if (
        mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ||
        mode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
      ) {
        store.setSystemDark(mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
      }
      store.shellStore.updateFontConfiguration(
        this.context.config?.fontSizeScale,
        this.context.config?.fontWeightScale
      );
      store.applyPersistedThemeMode();
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Color mode / preferences setup warning', err as Object);
    }
    try {
      initPromptImageDiskCache(this.context.cacheDir);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Prompt image disk cache init warning', err as Object);
    }
    OrbitPerfProbe.mark('cold.prefs_ready');

    const dbPath = `${this.context.databaseDir}/orbit_harmony_v2.sqlite`;
    OrbitHuksMasterKey.resolveOrCreateMasterKey(this.context).then((keyRes: OrbitMasterKeyResult) => {
      OrbitPerfProbe.mark('cold.huks_ready');
      store.keyProtectionMode = keyRes.protectionMode;
      store.initialize(dbPath, keyRes.masterKeyB64);
      OrbitPerfProbe.mark('cold.core_ready');
      OrbitPerfProbe.flushIfDue();
      orbitLogInfo('OrbitEntry', `OrbitHarmonyCore ready at ${dbPath}`);
    }).catch((err: Object) => {
      orbitLogError('OrbitEntry', 'OrbitHarmonyCore HUKS init failed', err);
    });

    this.applyLaunchWant(want);
    this.registerNetworkObserver();
    this.registerFoldableObserver();
    this.registerReducedMotionObserver();
    store.registerPushTokenSilently();
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.applyLaunchWant(want);
  }

  private applyLaunchWant(want: Want): void {
    const store = OrbitHarmonyStore.getInstance();
    const params = want.parameters;
    let eventKind = readParamString(params, 'event_kind');
    let requestId = readParamString(params, 'orbit_request_id');
    if (requestId.length === 0) {
      requestId = readParamString(params, 'request_id');
    }
    const rawSeqStr = readParamString(params, 'orbit_target_seq') || readParamString(params, 'seq');
    let targetSeq = rawSeqStr.length > 0 ? Number.parseInt(rawSeqStr, 10) : 0;
    if (!Number.isFinite(targetSeq) || targetSeq < 0) {
      targetSeq = 0;
    }
    let deepLink = want.uri !== undefined ? want.uri.trim() : '';
    let hostId = readParamString(params, 'orbit_host_id');
    if (hostId.length === 0) {
      hostId = readParamString(params, 'host_id');
    }
    let agentId = readParamString(params, 'orbit_agent_id');
    if (agentId.length === 0) {
      agentId = readParamString(params, 'agent_id');
    }

    if (deepLink.length === 0) {
      deepLink = readParamString(params, 'deep_link');
    }
    if (deepLink.length === 0) {
      deepLink = readParamString(params, 'orbit_open_uri');
    }
    if (deepLink.length === 0) {
      deepLink = readParamString(params, 'orbit_pair_uri');
    }

    // Parse HarmonyOS Push Kit nested extraData JSON when present
    const extraRaw = readParamString(params, 'extraData');
    if (extraRaw.length > 0 && extraRaw.startsWith('{')) {
      try {
        const parsed = JSON.parse(extraRaw) as OrbitPushExtraPayload;
        if (eventKind.length === 0 && typeof parsed.event_kind === 'string') {
          eventKind = parsed.event_kind.trim();
        }
        if (deepLink.length === 0 && typeof parsed.deep_link === 'string') {
          deepLink = parsed.deep_link.trim();
        }
        if (deepLink.length === 0 && typeof parsed.orbit_open_uri === 'string') {
          deepLink = parsed.orbit_open_uri.trim();
        }
        if (hostId.length === 0 && typeof parsed.host_id === 'string') {
          hostId = parsed.host_id.trim();
        }
        if (hostId.length === 0 && typeof parsed.orbit_host_id === 'string') {
          hostId = parsed.orbit_host_id.trim();
        }
        if (agentId.length === 0 && typeof parsed.agent_id === 'string') {
          agentId = parsed.agent_id.trim();
        }
        if (agentId.length === 0 && typeof parsed.orbit_agent_id === 'string') {
          agentId = parsed.orbit_agent_id.trim();
        }
        if (requestId.length === 0 && typeof parsed.request_id === 'string') {
          requestId = parsed.request_id.trim();
        }
        if (requestId.length === 0 && typeof parsed.orbit_request_id === 'string') {
          requestId = parsed.orbit_request_id.trim();
        }
        if (targetSeq === 0 && parsed.seq !== undefined) {
          const parsedSeq = typeof parsed.seq === 'number' ? parsed.seq : Number.parseInt(String(parsed.seq), 10);
          if (Number.isFinite(parsedSeq) && parsedSeq > 0) {
            targetSeq = Math.floor(parsedSeq);
          }
        }
        if (targetSeq === 0 && parsed.orbit_target_seq !== undefined) {
          const parsedSeq = typeof parsed.orbit_target_seq === 'number'
            ? parsed.orbit_target_seq
            : Number.parseInt(String(parsed.orbit_target_seq), 10);
          if (Number.isFinite(parsedSeq) && parsedSeq > 0) {
            targetSeq = Math.floor(parsedSeq);
          }
        }
      } catch (err) {
        orbitLogWarn('OrbitEntry', 'Failed to parse push extraData JSON', err as Object);
      }
    }

    const replayPathRaw = readParamString(params, 'orbit_perf_replay_path');
    if (replayPathRaw.length > 0) {
      const replayHost = readParamString(params, 'orbit_perf_replay_host') || 'replay-host';
      const replayAgent = readParamString(params, 'orbit_perf_replay_agent') || 'replay-agent';
      const filesRoot = this.context.filesDir;
      const candidatePath = replayPathRaw.startsWith('files://')
        ? `${filesRoot}/${replayPathRaw.substring('files://'.length)}`
        : replayPathRaw;
      const normalized = candidatePath.replace(/\\/g, '/');
      const normalizedRoot = filesRoot.replace(/\\/g, '/').replace(/\/+$/, '');
      const hasTraversal = normalized.split('/').indexOf('..') >= 0;
      const insideFilesDir =
        normalized.startsWith(`${normalizedRoot}/`) && !hasTraversal;
      if (!insideFilesDir) {
        orbitLogWarn('OrbitEntry', 'Rejected perf replay path outside sandbox filesDir');
        return;
      }
      try {
        const framesJson = fileIo.readTextSync(candidatePath);
        store.scheduleDebugStageReplay(replayHost, replayAgent, framesJson);
        orbitLogInfo('OrbitEntry', `Scheduled stage perf replay from ${candidatePath}`);
      } catch (err) {
        orbitLogError('OrbitEntry', `Failed to read perf replay fixture at ${candidatePath}`, err as Object);
      }
      return;
    }

    if (deepLink.length > 0) {
      const parsedOpen = parseOrbitOpenDeepLink(deepLink, eventKind, requestId, targetSeq);
      if (parsedOpen !== null) {
        store.openSessionFromDeepLink(
          parsedOpen.hostId,
          parsedOpen.agentId,
          parsedOpen.eventKind,
          parsedOpen.requestId,
          parsedOpen.targetSeq
        );
        return;
      }
    }
    if (hostId.length > 0) {
      store.openSessionFromDeepLink(hostId, agentId, eventKind, requestId, targetSeq);
      return;
    }
    if (deepLink.length > 0) {
      store.handleDeepLinkUri(deepLink, eventKind, requestId, targetSeq);
    }
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    const store = OrbitHarmonyStore.getInstance();
    const mode = newConfig.colorMode;
    if (
      mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ||
      mode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
    ) {
      store.setSystemDark(mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
      // Never call ApplicationContext.setColorMode() inside onConfigurationUpdate:
      // HarmonyOS dispatches onConfigurationUpdate synchronously from setColorMode(),
      // which would cause infinite recursion (RangeError: Stack overflow!).
      orbitApplyWindowSystemBars(store.palette.isDark);
    }
    if (newConfig.language !== undefined) {
      store.onLocaleUpdated();
    }
    if (newConfig.fontSizeScale !== undefined || newConfig.fontWeightScale !== undefined) {
      store.shellStore.updateFontConfiguration(newConfig.fontSizeScale, newConfig.fontWeightScale);
    }
    if (newConfig.screenDensity !== undefined) {
      resetCachedWindowDensityPx();
      if (this.mainWin !== null) {
        try {
          const uiCtx = this.mainWin.getUIContext();
          this.publishWindowRectSize(this.mainWin, uiCtx);
          this.queryAndPublishAllAvoidAreas(this.mainWin, uiCtx);
        } catch (err) {
          orbitLogWarn('OrbitEntry', 'Failed to refresh metrics after screenDensity change', err as Object);
        }
      }
    }
  }

  private cancelSuspendDelayIfActive(): void {
    if (this.suspendDelayId < 0) {
      return;
    }
    const reqId = this.suspendDelayId;
    this.suspendDelayId = -1;
    if (!canIUse('SystemCapability.ResourceSchedule.BackgroundTaskManager.TransientTask')) {
      return;
    }
    try {
      backgroundTaskManager.cancelSuspendDelay(reqId);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'cancelSuspendDelay warning', err as Object);
    }
  }

  private requestBackgroundSuspendDelay(): void {
    this.cancelSuspendDelayIfActive();
    if (!canIUse('SystemCapability.ResourceSchedule.BackgroundTaskManager.TransientTask')) {
      return;
    }
    try {
      const delayInfo = backgroundTaskManager.requestSuspendDelay('orbit-sync', (): void => {
        orbitLogInfo('OrbitEntry', 'Transient background suspend delay expiring; cancelling');
        this.cancelSuspendDelayIfActive();
      });
      this.suspendDelayId = delayInfo.requestId;
      orbitLogInfo(
        'OrbitEntry',
        `Requested transient suspend delay id=${delayInfo.requestId} actualMs=${delayInfo.actualDelayTime}`
      );
    } catch (err) {
      this.suspendDelayId = -1;
      orbitLogWarn('OrbitEntry', 'requestSuspendDelay unavailable', err as Object);
    }
  }

  onForeground(): void {
    this.cancelSuspendDelayIfActive();
    this.syncNetworkReachability();
    OrbitHarmonyStore.getInstance().onAppForeground();
  }

  onBackground(): void {
    this.requestBackgroundSuspendDelay();
    const delayId = this.suspendDelayId;
    OrbitHarmonyStore.getInstance().onAppBackgroundAsync().finally((): void => {
      if (this.suspendDelayId === delayId) {
        this.cancelSuspendDelayIfActive();
      }
    });
  }

  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL) {
      orbitLogWarn('OrbitEntry', `Memory pressure CRITICAL (${level}), trimming all caches`);
      OrbitHarmonyStore.getInstance().onMemoryPressure(true, 0);
    } else if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW) {
      orbitLogWarn('OrbitEntry', `Memory pressure LOW (${level}), trimming background caches`);
      OrbitHarmonyStore.getInstance().onMemoryPressure(false, 0);
    } else if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE) {
      orbitLogWarn('OrbitEntry', `Memory pressure MODERATE (${level}), retaining top 3 tail-windowed sessions`);
      OrbitHarmonyStore.getInstance().onMemoryPressure(false, 3);
    }
  }

  onDestroy(): void {
    this.unregisterWindowListeners();
    clearStageHostContext(this.context);
    this.cancelSuspendDelayIfActive();
    if (this.netConn !== null) {
      try {
        this.netConn.unregister((err) => {
          if (err !== undefined && err !== null) {
            orbitLogWarn('OrbitEntry', 'Network unregister warning', err as Object);
          }
        });
      } catch (err) {
        orbitLogWarn('OrbitEntry', 'Network unregister failed', err as Object);
      }
      this.netConn = null;
    }
    this.activeNetIds.clear();
    if (this.foldStatusHandler !== null) {
      try {
        display.off('foldStatusChange', this.foldStatusHandler);
      } catch (err) {
        orbitLogWarn('OrbitEntry', 'foldStatusChange unregister failed', err as Object);
      }
      this.foldStatusHandler = null;
    }
    if (this.animationReduceHandler !== null) {
      try {
        if (canIUse('SystemCapability.BarrierFree.Accessibility.Core')) {
          accessibility.offAnimationReduceStateChange(this.animationReduceHandler);
        }
      } catch (err) {
        orbitLogWarn('OrbitEntry', 'animationReduceStateChange unregister failed', err as Object);
      }
      this.animationReduceHandler = null;
    }
    // The runtime belongs to the process and is reused when the ability is recreated.
    OrbitHarmonyStore.getInstance().unbindAbilityContext(this.context);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    try {
      ThemeControl.setDefaultTheme(ORBIT_DEFAULT_THEME);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'ThemeControl.setDefaultTheme unavailable', err as Object);
    }
    // Pre-bind window, fullscreen layout, and system bar icon contrast before loadContent
    // so Frame 1 renders edge-to-edge without status bar contrast flash or double reflow.
    try {
      const preWin = windowStage.getMainWindowSync();
      orbitBindThemeWindow(preWin);
      if (deviceInfo.deviceType !== '2in1') {
        preWin.setWindowLayoutFullScreen(true).catch((fullErr: Object) => {
          orbitLogWarn('OrbitEntry', 'Pre-load setWindowLayoutFullScreen warning', fullErr);
        });
      }
      orbitApplyWindowSystemBars(OrbitHarmonyStore.getInstance().palette.isDark);
    } catch (preErr) {
      orbitLogWarn('OrbitEntry', 'Pre-load window configuration warning', preErr as Object);
    }
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        orbitLogError('OrbitEntry', 'Failed to load content', err as Object);
        return;
      }
      orbitMarkThemeWindowContentLoaded(true);
      orbitApplyWindowSystemBars(OrbitHarmonyStore.getInstance().palette.isDark);
      if (!this.coldLoadContentMarked) {
        this.coldLoadContentMarked = true;
        OrbitPerfProbe.mark('cold.load_content');
      }
      this.scheduleFirstFrameMark(windowStage);
      this.setupImmersiveWindow(windowStage);
    });
  }

  private scheduleFirstFrameMark(windowStage: window.WindowStage): void {
    if (this.coldFirstFrameMarked) {
      return;
    }
    try {
      const uiCtx = windowStage.getMainWindowSync().getUIContext();
      const firstFrameCallback = new OrbitFirstFrameCallback((): void => {
        if (!this.coldFirstFrameMarked) {
          this.coldFirstFrameMarked = true;
          OrbitPerfProbe.mark('cold.first_frame');
          OrbitPerfProbe.flushIfDue();
        }
      });
      uiCtx.postFrameCallback(firstFrameCallback);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to schedule cold.first_frame callback', err as Object);
    }
  }

  onWindowStageWillDestroy(_windowStage: window.WindowStage): void {
    this.unregisterWindowListeners();
  }

  onWindowStageDestroy(): void {
    this.unregisterWindowListeners();
    clearStageHostContext(this.context);
  }

  private unregisterWindowListeners(): void {
    if (this.mainWin === null) {
      return;
    }
    const win = this.mainWin;
    try {
      if (this.avoidAreaHandler !== null) {
        win.off('avoidAreaChange', this.avoidAreaHandler);
      }
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to unregister avoidAreaChange', err as Object);
    }
    try {
      if (this.keyboardWillShowHandler !== null && canIUse('SystemCapability.Window.SessionManager')) {
        win.off('keyboardWillShow', this.keyboardWillShowHandler);
      }
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to unregister keyboardWillShow', err as Object);
    }
    try {
      if (this.keyboardWillHideHandler !== null && canIUse('SystemCapability.Window.SessionManager')) {
        win.off('keyboardWillHide', this.keyboardWillHideHandler);
      }
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to unregister keyboardWillHide', err as Object);
    }
    try {
      if (this.windowSizeHandler !== null) {
        win.off('windowSizeChange', this.windowSizeHandler);
      }
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to unregister windowSizeChange', err as Object);
    }
    try {
      if (this.windowStatusHandler !== null && canIUse('SystemCapability.Window.SessionManager')) {
        win.off('windowStatusChange', this.windowStatusHandler);
      }
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to unregister windowStatusChange', err as Object);
    }
    try {
      if (this.titleButtonRectHandler !== null && canIUse('SystemCapability.Window.SessionManager')) {
        win.off('windowTitleButtonRectChange', this.titleButtonRectHandler);
      }
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to unregister windowTitleButtonRectChange', err as Object);
    }
    this.avoidAreaHandler = null;
    this.keyboardWillShowHandler = null;
    this.keyboardWillHideHandler = null;
    this.windowSizeHandler = null;
    this.windowStatusHandler = null;
    this.titleButtonRectHandler = null;
    this.mainWin = null;
    orbitBindThemeWindow(null);
    OrbitHarmonyStore.getInstance().bindUIContext(null);
  }

  private publishTitleButtonRect(rect: window.TitleButtonRect): void {
    const rightVp = Number.isFinite(rect.right) ? Math.max(0, rect.right) : 0;
    const widthVp = Number.isFinite(rect.width) ? Math.max(0, rect.width) : 0;
    const avoidVp = widthVp > 0 ? rightVp + widthVp + 8 : 0;
    OrbitHarmonyStore.getInstance().updateTitleButtonAvoidWidth(avoidVp, true);
  }

  private setupFreeWindowDecorFor2in1(mainWin: window.Window): void {
    if (deviceInfo.deviceType !== '2in1' || !canIUse('SystemCapability.Window.SessionManager')) {
      OrbitHarmonyStore.getInstance().updateTitleButtonAvoidWidth(0, false);
      return;
    }
    try {
      mainWin.setWindowDecorVisible(false);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'setWindowDecorVisible(false) unavailable', err as Object);
      OrbitHarmonyStore.getInstance().updateTitleButtonAvoidWidth(0, false);
      return;
    }
    try {
      mainWin.setWindowDecorHeight(OrbitTokens.TOP_BAR_HEIGHT);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'setWindowDecorHeight unavailable', err as Object);
    }
    try {
      const initialRect = mainWin.getTitleButtonRect();
      this.publishTitleButtonRect(initialRect);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'getTitleButtonRect failed', err as Object);
      OrbitHarmonyStore.getInstance().updateTitleButtonAvoidWidth(0, true);
    }
    try {
      this.titleButtonRectHandler = (nextRect: window.TitleButtonRect): void => {
        this.publishTitleButtonRect(nextRect);
      };
      mainWin.on('windowTitleButtonRectChange', this.titleButtonRectHandler);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'windowTitleButtonRectChange observer unavailable', err as Object);
      this.titleButtonRectHandler = null;
    }
  }

  private publishFoldCreaseRegion(uiCtx: UIContext | null): void {
    if (
      !canIUse('SystemCapability.Window.SessionManager') ||
      !canIUse('SystemCapability.WindowManager.WindowManager.Core')
    ) {
      return;
    }
    try {
      if (!display.isFoldable()) {
        OrbitHarmonyStore.getInstance().updateFoldCreaseHeight(0);
        return;
      }
      const region = display.getCurrentFoldCreaseRegion();
      let maxCreasePx = 0;
      const rects = region.creaseRects;
      for (let i = 0; i < rects.length; i += 1) {
        const h = rects[i].height;
        if (Number.isFinite(h) && h > maxCreasePx) {
          maxCreasePx = h;
        }
      }
      const creaseVp = maxCreasePx > 0
        ? (uiCtx !== null ? uiCtx.px2vp(maxCreasePx) : maxCreasePx)
        : 0;
      OrbitHarmonyStore.getInstance().updateFoldCreaseHeight(creaseVp);
    } catch (_err) {
      // Non-foldable or restricted build without fold crease metrics.
    }
  }

  private registerFoldableObserver(): void {
    if (!canIUse('SystemCapability.Window.SessionManager')) {
      return;
    }
    try {
      const foldable = display.isFoldable();
      const initialStatus = foldable
        ? mapFoldStatusToSlug(display.getFoldStatus())
        : 'unknown';
      OrbitHarmonyStore.getInstance().updateFoldPosture(foldable, initialStatus);

      if (foldable) {
        this.foldStatusHandler = (nextStatus: display.FoldStatus): void => {
          const slug = mapFoldStatusToSlug(nextStatus);
          OrbitHarmonyStore.getInstance().updateFoldPosture(true, slug);
          if (this.mainWin !== null) {
            try {
              const uiCtx = this.mainWin.getUIContext();
              this.queryAndPublishAllAvoidAreas(this.mainWin, uiCtx);
              this.publishFoldCreaseRegion(uiCtx);
            } catch (err) {
              orbitLogWarn('OrbitEntry', 'Avoid area refresh on foldStatusChange failed', err as Object);
            }
          }
        };
        display.on('foldStatusChange', this.foldStatusHandler);
      }
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Foldable display observer unavailable', err as Object);
    }
  }

  private resolveBearersIsCellular(bearers: connection.NetBearType[]): boolean {
    let hasCellular = false;
    for (let i = 0; i < bearers.length; i += 1) {
      if (
        bearers[i] === connection.NetBearType.BEARER_WIFI ||
        bearers[i] === connection.NetBearType.BEARER_ETHERNET
      ) {
        return false;
      }
      if (bearers[i] === connection.NetBearType.BEARER_CELLULAR) {
        hasCellular = true;
      }
    }
    return hasCellular;
  }

  private queryDefaultNetIsCellular(): boolean {
    if (!canIUse('SystemCapability.Communication.NetManager.Core')) {
      return false;
    }
    try {
      const defaultNet = connection.getDefaultNetSync();
      if (defaultNet.netId <= 0) {
        return false;
      }
      const caps = connection.getNetCapabilitiesSync(defaultNet);
      const bearers = caps.bearerTypes ?? [];
      return this.resolveBearersIsCellular(bearers);
    } catch (_err) {
      return this.lastNetworkIsCellular;
    }
  }

  private syncNetworkReachability(): void {
    if (!canIUse('SystemCapability.Communication.NetManager.Core')) {
      return;
    }
    try {
      const isOnline = connection.hasDefaultNetSync();
      const isCellular = isOnline ? this.queryDefaultNetIsCellular() : false;
      this.lastNetworkIsCellular = isCellular;
      const store = OrbitHarmonyStore.getInstance();
      store.setNetworkOffline(!isOnline);
      store.onNetworkStateChanged(isOnline, isCellular);
    } catch (_err) {
      // Leave current reachability unchanged if NetManager query fails on restricted builds.
    }
  }

  private registerNetworkObserver(): void {
    if (!canIUse('SystemCapability.Communication.NetManager.Core')) {
      return;
    }
    try {
      this.syncNetworkReachability();
      const conn = connection.createNetConnection();
      conn.on('netAvailable', (handle: connection.NetHandle) => {
        this.activeNetIds.add(handle.netId);
        const isCellular = this.queryDefaultNetIsCellular();
        this.lastNetworkIsCellular = isCellular;
        const store = OrbitHarmonyStore.getInstance();
        store.setNetworkOffline(false);
        store.onNetworkStateChanged(true, isCellular);
      });
      conn.on('netLost', (handle: connection.NetHandle) => {
        this.activeNetIds.delete(handle.netId);
        let offline = this.activeNetIds.size === 0;
        try {
          offline = !connection.hasDefaultNetSync();
        } catch (_err) {
          offline = this.activeNetIds.size === 0;
        }
        const isCellular = offline ? false : this.queryDefaultNetIsCellular();
        this.lastNetworkIsCellular = isCellular;
        const store = OrbitHarmonyStore.getInstance();
        store.setNetworkOffline(offline);
        store.onNetworkStateChanged(!offline, isCellular);
      });
      conn.on('netUnavailable', () => {
        this.activeNetIds.clear();
        this.lastNetworkIsCellular = false;
        const store = OrbitHarmonyStore.getInstance();
        store.setNetworkOffline(true);
        store.onNetworkStateChanged(false, false);
      });
      conn.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
        const bearers = info.netCap?.bearerTypes ?? [];
        const caps = info.netCap?.networkCap ?? [];
        const hasInternetCap = caps.length === 0 || caps.includes(connection.NetCap.NET_CAPABILITY_INTERNET);
        const store = OrbitHarmonyStore.getInstance();
        if (bearers.length > 0 && hasInternetCap) {
          if (info.netHandle !== undefined && info.netHandle !== null) {
            this.activeNetIds.add(info.netHandle.netId);
          }
          store.setNetworkOffline(false);
        }
        const isCellular = this.resolveBearersIsCellular(bearers);
        const sig = bearers.slice().sort().join(',');
        if (sig.length > 0 && sig !== this.lastBearerSig) {
          this.lastBearerSig = sig;
          this.lastNetworkIsCellular = isCellular;
          store.onNetworkStateChanged(!store.isNetworkOffline, isCellular);
        }
      });
      conn.register((err) => {
        if (err !== undefined && err !== null) {
          orbitLogWarn('OrbitEntry', 'Network observer register failed', err as Object);
        }
      });
      this.netConn = conn;
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Network observer unavailable', err as Object);
    }
  }

  private registerReducedMotionObserver(): void {
    if (!canIUse('SystemCapability.BarrierFree.Accessibility.Core')) {
      return;
    }
    try {
      const enabled = accessibility.isAnimationReduceEnabledSync();
      OrbitHarmonyStore.getInstance().setReducedMotion(enabled);
      this.animationReduceHandler = (nextState: boolean): void => {
        OrbitHarmonyStore.getInstance().setReducedMotion(nextState);
      };
      accessibility.onAnimationReduceStateChange(this.animationReduceHandler);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Reduced-motion observer unavailable', err as Object);
      this.animationReduceHandler = null;
    }
  }

  private resolveWindowPixelRect(mainWin: window.Window): [number, number, number] {
    try {
      const props = mainWin.getWindowProperties();
      if (props.windowRect.width > 0 && props.windowRect.height > 0) {
        return [props.windowRect.top, props.windowRect.width, props.windowRect.height];
      }
    } catch (_winErr) {
      // Fall back to default display bounds when window properties are unavailable
    }
    try {
      const disp = display.getDefaultDisplaySync();
      return [0, disp.width, disp.height];
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to query display dimensions', err as Object);
      return [0, 0, 0];
    }
  }

  private resolveWindowPixelBounds(mainWin: window.Window): [number, number] {
    const rect = this.resolveWindowPixelRect(mainWin);
    return [rect[1], rect[2]];
  }

  private queryAndPublishAllAvoidAreas(mainWin: window.Window, uiCtx: UIContext): void {
    const bounds = this.resolveWindowPixelBounds(mainWin);
    const windowW = bounds[0];
    const windowH = bounds[1];

    try {
      this.systemInsets = extractAvoidInsetsPx(
        mainWin.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM),
        windowW,
        windowH
      );
      this.navIndicatorInsets = extractAvoidInsetsPx(
        mainWin.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR),
        windowW,
        windowH
      );
      this.cutoutInsets = extractAvoidInsetsPx(
        mainWin.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT),
        windowW,
        windowH
      );
      try {
        this.floatNavInsets = extractAvoidInsetsPx(
          mainWin.getWindowAvoidArea(window.AvoidAreaType.TYPE_FLOAT_NAVIGATION),
          windowW,
          windowH
        );
      } catch (_floatErr) {
        this.floatNavInsets = zeroInsets();
      }
      const kbArea = mainWin.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD);
      const kbPx = resolveKeyboardAvoidAreaHeightPx(kbArea, windowH);
      const nextKbVp = kbPx > 0 ? Math.max(0, Math.round(uiCtx.px2vp(kbPx))) : 0;
      if (!(nextKbVp > 0 && this.keyboardVp === 0 && (Date.now() - this.lastWillHideAtMs) < 180)) {
        this.keyboardVp = nextKbVp;
      }
      this.publishMergedSafeArea(uiCtx);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Failed to query avoid areas', err as Object);
    }
  }

  private publishWindowRectSize(mainWin: window.Window, uiCtx: UIContext): void {
    try {
      const props = mainWin.getWindowProperties();
      if (props.windowRect.width > 0 || props.windowRect.height > 0) {
        OrbitHarmonyStore.getInstance().updateWindowSize(
          uiCtx.px2vp(props.windowRect.width),
          uiCtx.px2vp(props.windowRect.height)
        );
      }
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'WindowRect query failed', err as Object);
    }
  }

  private publishMergedSafeArea(uiCtx: UIContext): void {
    const merged = mergeInsets(
      mergeInsets(this.systemInsets, this.navIndicatorInsets),
      mergeInsets(this.cutoutInsets, this.floatNavInsets)
    );
    OrbitHarmonyStore.getInstance().updateSafeArea(
      uiCtx.px2vp(merged.top),
      uiCtx.px2vp(merged.bottom),
      this.keyboardVp,
      uiCtx.px2vp(merged.left),
      uiCtx.px2vp(merged.right)
    );
  }

  private async setupImmersiveWindow(windowStage: window.WindowStage): Promise<void> {
    try {
      this.unregisterWindowListeners();
      const mainWin = windowStage.getMainWindowSync();
      this.mainWin = mainWin;
      orbitBindThemeWindow(mainWin);
      const uiCtx = mainWin.getUIContext();
      OrbitHarmonyStore.getInstance().bindUIContext(uiCtx);
      // Use KeyboardAvoidMode.NONE + API 20+ keyboardWillShow/keyboardWillHide so BOTH keyboard
      // rise AND dismiss glide at 120Hz locked to the exact system IME curve (fixing RESIZE's
      // abrupt un-animated snap on show vs animated hide while keeping TopBar pinned at top).
      // Modal bindSheets keep their own independent SheetKeyboardAvoidMode.
      uiCtx.setKeyboardAvoidMode(KeyboardAvoidMode.NONE);
      // Publish initial window dimensions and avoid areas synchronously before IPC awaits
      // so frame 1 paints at the real breakpoint and safe-area insets with zero flash.
      this.publishWindowRectSize(mainWin, uiCtx);
      this.queryAndPublishAllAvoidAreas(mainWin, uiCtx);

      this.avoidAreaHandler = (opts: window.AvoidAreaOptions): void => {
        try {
          const bounds = this.resolveWindowPixelBounds(mainWin);
          const windowW = bounds[0];
          const windowH = bounds[1];

          if (opts.type === window.AvoidAreaType.TYPE_SYSTEM) {
            this.systemInsets = extractAvoidInsetsPx(opts.area, windowW, windowH);
            this.publishMergedSafeArea(uiCtx);
          } else if (opts.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
            this.navIndicatorInsets = extractAvoidInsetsPx(opts.area, windowW, windowH);
            this.publishMergedSafeArea(uiCtx);
          } else if (opts.type === window.AvoidAreaType.TYPE_CUTOUT) {
            this.cutoutInsets = extractAvoidInsetsPx(opts.area, windowW, windowH);
            this.publishMergedSafeArea(uiCtx);
          } else if (opts.type === window.AvoidAreaType.TYPE_FLOAT_NAVIGATION) {
            this.floatNavInsets = extractAvoidInsetsPx(opts.area, windowW, windowH);
            this.publishMergedSafeArea(uiCtx);
          } else if (opts.type === window.AvoidAreaType.TYPE_KEYBOARD) {
            const kbPx = resolveKeyboardAvoidAreaHeightPx(opts.area, windowH);
            const nextKbVp = kbPx > 0 ? Math.max(0, Math.round(uiCtx.px2vp(kbPx))) : 0;
            // Ignore stale non-zero avoidArea notifications during the ~360ms IME hide spring.
            if (nextKbVp > 0 && this.keyboardVp === 0 && (Date.now() - this.lastWillHideAtMs) < 380) {
              return;
            }
            // Only apply avoidAreaChange fallback when keyboardWillShow/Hide hasn't already
            // scheduled the exact same target height (e.g. IME toolbar resize or fallback path).
            if (Math.abs(nextKbVp - this.keyboardVp) > 2) {
              this.keyboardVp = nextKbVp;
              const store = OrbitHarmonyStore.getInstance();
              store.updateKeyboardAvoidance(
                nextKbVp,
                resolveKeyboardAnimateParam(null, store.reducedMotion)
              );
            }
          }
        } catch (err) {
          orbitLogWarn('OrbitEntry', 'avoidAreaChange handling failed', err as Object);
        }
      };
      mainWin.on('avoidAreaChange', this.avoidAreaHandler);

      if (canIUse('SystemCapability.Window.SessionManager')) {
        try {
          this.keyboardWillShowHandler = (info: window.KeyboardInfo): void => {
            try {
              this.lastWillHideAtMs = 0;
              const winRect = this.resolveWindowPixelRect(mainWin);
              const kbPx = resolveKeyboardEndHeightPx(info, winRect[0], winRect[2]);
              const nextKbVp = kbPx > 0 ? Math.max(0, Math.round(uiCtx.px2vp(kbPx))) : 0;
              this.keyboardVp = nextKbVp;
              const store = OrbitHarmonyStore.getInstance();
              const animParam = resolveKeyboardAnimateParam(info, store.reducedMotion);
              store.updateKeyboardAvoidance(nextKbVp, animParam);
            } catch (err) {
              orbitLogWarn('OrbitEntry', 'keyboardWillShow handling failed', err as Object);
            }
          };
          mainWin.on('keyboardWillShow', this.keyboardWillShowHandler);

          this.keyboardWillHideHandler = (info: window.KeyboardInfo): void => {
            try {
              this.lastWillHideAtMs = Date.now();
              this.keyboardVp = 0;
              const store = OrbitHarmonyStore.getInstance();
              const animParam = resolveKeyboardAnimateParam(info, store.reducedMotion);
              store.updateKeyboardAvoidance(0, animParam);
            } catch (err) {
              orbitLogWarn('OrbitEntry', 'keyboardWillHide handling failed', err as Object);
            }
          };
          mainWin.on('keyboardWillHide', this.keyboardWillHideHandler);
        } catch (err) {
          orbitLogWarn('OrbitEntry', 'keyboardWillShow/Hide registration unavailable', err as Object);
          this.keyboardWillShowHandler = null;
          this.keyboardWillHideHandler = null;
        }
      }

      this.windowSizeHandler = (size: window.Size): void => {
        try {
          OrbitHarmonyStore.getInstance().updateWindowSize(
            uiCtx.px2vp(size.width),
            uiCtx.px2vp(size.height)
          );
          this.queryAndPublishAllAvoidAreas(mainWin, uiCtx);
          this.publishFoldCreaseRegion(uiCtx);
        } catch (err) {
          orbitLogWarn('OrbitEntry', 'windowSizeChange handling failed', err as Object);
        }
      };
      mainWin.on('windowSizeChange', this.windowSizeHandler);

      if (canIUse('SystemCapability.Window.SessionManager')) {
        try {
          const initialStatus = mainWin.getWindowStatus();
          OrbitHarmonyStore.getInstance().updateWindowStatus(mapWindowStatusToSlug(initialStatus));
        } catch (_statusErr) {
          // Non-free-window or restricted build without getWindowStatus.
        }
        try {
          this.windowStatusHandler = (nextStatus: window.WindowStatusType): void => {
            OrbitHarmonyStore.getInstance().updateWindowStatus(mapWindowStatusToSlug(nextStatus));
          };
          mainWin.on('windowStatusChange', this.windowStatusHandler);
        } catch (err) {
          orbitLogWarn('OrbitEntry', 'windowStatusChange observer unavailable', err as Object);
          this.windowStatusHandler = null;
        }
      }

      this.publishFoldCreaseRegion(uiCtx);

      if (deviceInfo.deviceType !== '2in1') {
        try {
          await mainWin.setWindowLayoutFullScreen(true);
        } catch (err) {
          orbitLogWarn('OrbitEntry', 'setWindowLayoutFullScreen not applied', err as Object);
        }
        if (this.mainWin !== mainWin) {
          return;
        }
      }

      orbitApplyWindowSystemBars(OrbitHarmonyStore.getInstance().palette.isDark);
      this.setupFreeWindowDecorFor2in1(mainWin);

      if (deviceInfo.deviceType !== '2in1') {
        try {
          await mainWin.setFloatNavigationAvoidAreaEnabled(true);
        } catch (err) {
          orbitLogWarn('OrbitEntry', 'setFloatNavigationAvoidAreaEnabled unavailable', err as Object);
        }
        if (this.mainWin !== mainWin) {
          return;
        }
      }

      this.queryAndPublishAllAvoidAreas(mainWin, uiCtx);
      this.publishWindowRectSize(mainWin, uiCtx);
    } catch (err) {
      orbitLogWarn('OrbitEntry', 'Immersive window setup failed', err as Object);
    }
  }
}
