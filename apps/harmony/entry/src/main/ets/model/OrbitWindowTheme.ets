import { ConfigurationConstant, common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { DARK_PALETTE, LIGHT_PALETTE } from '../theme/OrbitTokens';
import { orbitLogWarn } from './OrbitLogger';

let boundAppContext: common.ApplicationContext | null = null;
let boundMainWindow: window.Window | null = null;
let testColorModeSetter: ((mode: ConfigurationConstant.ColorMode) => void) | null = null;
let testSystemBarSetter: ((props: window.SystemBarProperties) => Promise<void>) | null = null;
let preferredThemeMode: string = 'system';
let lastAppliedColorMode: ConfigurationConstant.ColorMode | null = null;
let isApplyingColorMode: boolean = false;

export function orbitBindThemeApplicationContext(ctx: common.ApplicationContext | null): void {
  if (ctx === boundAppContext) {
    return;
  }
  boundAppContext = ctx;
  lastAppliedColorMode = null;
}

export function orbitBindThemeWindow(win: window.Window | null): void {
  boundMainWindow = win;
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
  const contentHex = isDark
    ? DARK_PALETTE.statusBarContentHex
    : LIGHT_PALETTE.statusBarContentHex;
  const barProps: window.SystemBarProperties = {
    statusBarColor: '#00000000',
    navigationBarColor: '#00000000',
    statusBarContentColor: contentHex,
    navigationBarContentColor: contentHex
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
