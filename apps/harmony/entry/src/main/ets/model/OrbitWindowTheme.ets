import { ConfigurationConstant, common } from '@kit.AbilityKit';
import { display, window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import {
  DARK_PALETTE,
  LIGHT_PALETTE,
  resetOrbitSegmentColorMetricsCache
} from '../theme/OrbitTokens';
import { orbitLogWarn } from './OrbitLogger';

let boundAppContext: common.ApplicationContext | null = null;
let boundMainWindow: window.Window | null = null;
let testColorModeSetter: ((mode: ConfigurationConstant.ColorMode) => void) | null = null;
let testSystemBarSetter: ((props: window.SystemBarProperties) => Promise<void>) | null = null;
let preferredThemeMode: string = 'system';
let lastAppliedColorMode: ConfigurationConstant.ColorMode | null = null;
let isApplyingColorMode: boolean = false;
let cachedWindowDensityPx: number = 0;
let cachedFallbackDensityPx: number = 0;

export function orbitBindThemeApplicationContext(ctx: common.ApplicationContext | null): void {
  if (ctx === boundAppContext) {
    return;
  }
  boundAppContext = ctx;
  lastAppliedColorMode = null;
}

export function resetCachedWindowDensityPx(): void {
  cachedWindowDensityPx = 0;
  cachedFallbackDensityPx = 0;
}

const WINDOW_BG_LIGHT_HEX: string = '#FCFCFE';
const WINDOW_BG_DARK_HEX: string = '#17181E';
let boundWindowContentLoaded: boolean = false;

export function orbitMarkThemeWindowContentLoaded(loaded: boolean): void {
  boundWindowContentLoaded = loaded;
}

export function orbitApplyWindowBackground(isDark: boolean): void {
  if (boundMainWindow === null || !boundWindowContentLoaded) {
    return;
  }
  try {
    boundMainWindow.setWindowBackgroundColor(isDark ? WINDOW_BG_DARK_HEX : WINDOW_BG_LIGHT_HEX);
  } catch (err) {
    orbitLogWarn('OrbitWindowTheme', 'setWindowBackgroundColor failed', err as Object);
  }
}

export function orbitBindThemeWindow(win: window.Window | null): void {
  boundMainWindow = win;
  if (win === null) {
    boundWindowContentLoaded = false;
  }
  resetCachedWindowDensityPx();
  if (win !== null) {
    try {
      const px100 = win.getUIContext().vp2px(100);
      if (Number.isFinite(px100) && px100 > 0) {
        cachedWindowDensityPx = px100 / 100;
      }
    } catch (_err) {
      cachedWindowDensityPx = 0;
    }
  }
}

/**
 * Returns the cached virtual-pixel density (`px` per `1vp`) via the bound window's
 * `UIContext.vp2px` (preferred API 18+ path), falling back to default display density or `1`
 * in headless/unit-test environments.
 */
export function orbitResolveThemeDisplayDensity(): number {
  if (cachedWindowDensityPx > 0) {
    return cachedWindowDensityPx;
  }
  if (boundMainWindow !== null) {
    try {
      const px100 = boundMainWindow.getUIContext().vp2px(100);
      if (Number.isFinite(px100) && px100 > 0) {
        cachedWindowDensityPx = px100 / 100;
        return cachedWindowDensityPx;
      }
    } catch (_err) {
      // Fall through to default display density.
    }
  }
  if (cachedFallbackDensityPx > 0) {
    return cachedFallbackDensityPx;
  }
  try {
    if (canIUse('SystemCapability.WindowManager.WindowManager.Core')) {
      const d = display.getDefaultDisplaySync().densityPixels;
      if (Number.isFinite(d) && d > 0) {
        cachedFallbackDensityPx = d;
        return d;
      }
    }
  } catch (_err) {
    // Headless/unit-test environments without WindowManager fall back to 1x.
  }
  return 1;
}

export function orbitBindThemeHandlersForTest(
  colorModeSetter: ((mode: ConfigurationConstant.ColorMode) => void) | null,
  systemBarSetter: ((props: window.SystemBarProperties) => Promise<void>) | null
): void {
  boundAppContext = null;
  boundMainWindow = null;
  testColorModeSetter = colorModeSetter;
  testSystemBarSetter = systemBarSetter;
  lastAppliedColorMode = null;
  isApplyingColorMode = false;
  preferredThemeMode = 'system';
  cachedWindowDensityPx = 0;
  cachedFallbackDensityPx = 0;
  resetOrbitSegmentColorMetricsCache();
}

export function orbitIsLegacyThemeMode(mode: string): boolean {
  const clean = mode.trim().toLowerCase();
  return clean === 'graphite' || clean === 'oled';
}

export function orbitNormalizeThemeMode(mode: string): string {
  const clean = mode.trim().toLowerCase();
  if (clean === 'light') {
    return 'light';
  }
  if (clean === 'dark' || clean === 'graphite' || clean === 'oled') {
    return 'dark';
  }
  return 'system';
}

export function orbitSetThemeModePreference(mode: string): void {
  preferredThemeMode = orbitNormalizeThemeMode(mode);
}

export function orbitResolveTargetColorMode(
  mode: string = preferredThemeMode
): ConfigurationConstant.ColorMode {
  const normalized = orbitNormalizeThemeMode(mode);
  if (normalized === 'light') {
    return ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  }
  if (normalized === 'dark') {
    return ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }
  return ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
}

/**
 * Synchronizes HarmonyOS `ApplicationContext.setColorMode(target)` for the preferred theme.
 * Guards against synchronous re-entry from `UIAbility.onConfigurationUpdate` and skips
 * redundant updates when the target mode has already been applied to the current context.
 */
export function orbitApplyAppColorMode(): boolean {
  if (isApplyingColorMode) {
    return false;
  }
  const target = orbitResolveTargetColorMode(preferredThemeMode);
  if (lastAppliedColorMode === target) {
    return false;
  }
  if (testColorModeSetter !== null) {
    isApplyingColorMode = true;
    try {
      testColorModeSetter(target);
      lastAppliedColorMode = target;
      resetOrbitSegmentColorMetricsCache();
      return true;
    } catch (err) {
      orbitLogWarn('OrbitWindowTheme', 'setColorMode failed', err as Object);
      return false;
    } finally {
      isApplyingColorMode = false;
    }
  }
  if (boundAppContext === null) {
    return false;
  }
  isApplyingColorMode = true;
  try {
    boundAppContext.setColorMode(target);
    lastAppliedColorMode = target;
    resetOrbitSegmentColorMetricsCache();
    return true;
  } catch (err) {
    orbitLogWarn('OrbitWindowTheme', 'setColorMode failed', err as Object);
    return false;
  } finally {
    isApplyingColorMode = false;
  }
}

/**
 * Synchronizes only the window system bar content colors without calling
 * `ApplicationContext.setColorMode`. Safe to invoke from `onConfigurationUpdate`
 * and window initialization hooks.
 */
export function orbitApplyWindowSystemBars(isDark: boolean): void {
  resetOrbitSegmentColorMetricsCache();
  const contentHex = isDark
    ? DARK_PALETTE.statusBarContentHex
    : LIGHT_PALETTE.statusBarContentHex;
  const barProps: window.SystemBarProperties = {
    statusBarColor: '#00000000',
    navigationBarColor: '#00000000',
    statusBarContentColor: contentHex,
    navigationBarContentColor: contentHex,
    enableStatusBarAnimation: true,
    enableNavigationBarAnimation: true
  };

  if (testSystemBarSetter !== null) {
    try {
      testSystemBarSetter(barProps).catch((err: Object) => {
        orbitLogWarn('OrbitWindowTheme', 'setWindowSystemBarProperties failed', err);
      });
    } catch (err) {
      orbitLogWarn('OrbitWindowTheme', 'System bar theme sync unavailable', err as Object);
    }
    return;
  }

  if (boundMainWindow === null) {
    return;
  }

  orbitApplyWindowBackground(isDark);

  // `setWindowSystemBarProperties` is unavailable on 2in1 free-window devices; guard explicitly.
  if (
    deviceInfo.deviceType === '2in1' ||
    !canIUse('SystemCapability.WindowManager.WindowManager.Core')
  ) {
    return;
  }

  try {
    boundMainWindow.setWindowSystemBarProperties(barProps).catch((err: Object) => {
      orbitLogWarn('OrbitWindowTheme', 'setWindowSystemBarProperties failed', err);
    });
  } catch (err) {
    orbitLogWarn('OrbitWindowTheme', 'System bar theme sync unavailable', err as Object);
  }
}

/**
 * Synchronizes HarmonyOS application color mode and window system bar content colors
 * in strict order: `appContext.setColorMode(target)` first, then
 * `mainWindow.setWindowSystemBarProperties(...)`.
 */
export function orbitApplySystemBarTheme(isDark: boolean): void {
  orbitApplyAppColorMode();
  orbitApplyWindowSystemBars(isDark);
}
