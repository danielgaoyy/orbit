import {
  ColorMetrics,
  CustomColors,
  CustomTheme,
  LengthMetrics,
  SymbolGlyphModifier,
  uiMaterial
} from '@kit.ArkUI';
import { orbitLogInfo, orbitLogWarn } from '../model/OrbitLogger';
import { OrbitGlyph, OrbitSymbolSource } from './OrbitSymbolFont';

class OrbitCustomColors implements CustomColors {
  public brand: ResourceColor = $r('app.color.orbit_brand');
  public warning: ResourceColor = $r('app.color.orbit_status_warning');
  public alert: ResourceColor = $r('app.color.orbit_status_danger');
  public confirm: ResourceColor = $r('app.color.orbit_status_direct');
  public fontPrimary: ResourceColor = $r('app.color.orbit_ink_primary');
  public fontSecondary: ResourceColor = $r('app.color.orbit_ink_secondary');
  public fontTertiary: ResourceColor = $r('app.color.orbit_ink_tertiary');
  public fontFourth: ResourceColor = $r('app.color.orbit_ink_faint');
  public fontEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public fontOnPrimary: ResourceColor = $r('app.color.orbit_on_brand');
  public iconPrimary: ResourceColor = $r('app.color.orbit_ink_primary');
  public iconSecondary: ResourceColor = $r('app.color.orbit_ink_secondary');
  public iconTertiary: ResourceColor = $r('app.color.orbit_ink_tertiary');
  public iconEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public iconSubEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public iconOnPrimary: ResourceColor = $r('app.color.orbit_on_brand');
  public backgroundPrimary: ResourceColor = $r('app.color.orbit_surface_base');
  public backgroundSecondary: ResourceColor = $r('app.color.orbit_surface_grouped');
  public backgroundTertiary: ResourceColor = $r('app.color.orbit_surface_recessed');
  public backgroundFourth: ResourceColor = $r('app.color.orbit_surface_subtle');
  public backgroundEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public compBackgroundPrimary: ResourceColor = $r('app.color.orbit_surface_raised');
  public compBackgroundSecondary: ResourceColor = $r('app.color.orbit_surface_subtle');
  public compBackgroundTertiary: ResourceColor = $r('app.color.orbit_surface_subtle');
  public compBackgroundEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public compEmphasizeSecondary: ResourceColor = $r('app.color.orbit_accent_soft');
  public compEmphasizeTertiary: ResourceColor = $r('app.color.orbit_accent_soft');
  public compDivider: ResourceColor = $r('app.color.orbit_border_subtle');
  public interactiveFocus: ResourceColor = $r('app.color.orbit_brand');
  public interactiveActive: ResourceColor = $r('app.color.orbit_brand');
}

class OrbitBrandTheme implements CustomTheme {
  public colors: CustomColors = new OrbitCustomColors();
}

export const ORBIT_DEFAULT_THEME: CustomTheme = new OrbitBrandTheme();

function resourceCacheKey(res: Resource): string {
  return `r:${res.id ?? 0}_${res.bundleName ?? ''}_${res.moduleName ?? ''}`;
}

function colorCacheKey(color: ResourceColor): string {
  if (typeof color === 'string') {
    return `s:${color}`;
  }
  if (typeof color === 'number') {
    return `n:${color}`;
  }
  return resourceCacheKey(color as Resource);
}

function numericOrResourceKey(val: number | Resource | undefined): string {
  if (val === undefined) {
    return 'u';
  }
  if (typeof val === 'number') {
    return `${val}`;
  }
  return resourceCacheKey(val as Resource);
}

function shadowCacheKey(shadowStyle?: ShadowOptions | ShadowStyle): string {
  if (shadowStyle === undefined) {
    return 'none';
  }
  if (typeof shadowStyle === 'number') {
    return `st:${shadowStyle}`;
  }
  const opts: ShadowOptions = shadowStyle;
  const col = opts.color;
  let colKey: string = 'u';
  if (col !== undefined) {
    if (typeof col === 'string') {
      colKey = `s:${col}`;
    } else if (typeof col === 'number') {
      colKey = `n:${col}`;
    } else {
      colKey = resourceCacheKey(col as Resource);
    }
  }
  const typeKey: string = opts.type !== undefined ? `${opts.type}` : 'u';
  const fillKey: string = opts.fill === true ? '1' : (opts.fill === false ? '0' : 'u');
  return `so:${numericOrResourceKey(opts.radius)}|${typeKey}|${colKey}|${numericOrResourceKey(opts.offsetX)}|${numericOrResourceKey(opts.offsetY)}|${fillKey}`;
}

export function orbitColorMetrics(color: ResourceColor): ColorMetrics | undefined {
  try {
    return ColorMetrics.resourceColor(color);
  } catch (err) {
    orbitLogWarn('OrbitTokens', 'Failed to convert ColorMetrics', err as Object);
    return undefined;
  }
}

const SEGMENT_COLOR_METRICS_CACHE: Map<string, ColorMetrics> = new Map<string, ColorMetrics>();

/**
 * Clears cached `ColorMetrics` entries for `CapsuleSegmentButtonV2` when the active
 * application or system color mode changes so dual-mode `$r('app.color.*')` tokens re-resolve.
 */
export function resetOrbitSegmentColorMetricsCache(): void {
  SEGMENT_COLOR_METRICS_CACHE.clear();
}

function cachedSegmentColorMetrics(
  slot: string,
  isDark: boolean,
  color: ResourceColor
): ColorMetrics | undefined {
  const key = `${slot}|${isDark ? 1 : 0}|${colorCacheKey(color)}`;
  const hit = SEGMENT_COLOR_METRICS_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const resolved = orbitColorMetrics(color);
  if (resolved !== undefined) {
    if (SEGMENT_COLOR_METRICS_CACHE.size >= 16) {
      SEGMENT_COLOR_METRICS_CACHE.clear();
    }
    SEGMENT_COLOR_METRICS_CACHE.set(key, resolved);
  }
  return resolved;
}

export function orbitSegmentSelectedBg(palette: OrbitThemePalette): ColorMetrics | undefined {
  return cachedSegmentColorMetrics('bg', palette.isDark, palette.accentPrimary);
}

export function orbitSegmentSelectedFg(palette: OrbitThemePalette): ColorMetrics | undefined {
  return cachedSegmentColorMetrics('fg', palette.isDark, palette.onAccent);
}

export class OrbitTokens {
  // Strict 4-size global typography scale (fp): 20 / 16 / 14 / 12
  // Per-page budget (including popups/menus/sheets): at most 3 distinct sizes:
  //   - Main Workspace, Settings, Personal Agent Setup: 20 / 14 / 12
  //   - Modal Sheets: 16 / 14 / 12
  //   - Sidebar, Briefing, Side Panel, Menus & Popovers: 14 / 12
  public static readonly FONT_TITLE: number = 20;
  public static readonly FONT_SHEET_TITLE: number = 16;
  public static readonly FONT_BODY: number = 14;
  public static readonly FONT_SUBHEAD: number = 14;
  public static readonly FONT_META: number = 12;

  // Calibrated Reading & Prose Line Heights (fp) — matches Desktop 1.6–1.65x reading cadence
  public static readonly LINE_HEIGHT_PROSE: number = 24;
  public static readonly LINE_HEIGHT_BUBBLE: number = 23;
  public static readonly LINE_HEIGHT_HEADING: number = 24;
  public static readonly LINE_HEIGHT_HEADING_SM: number = 22;
  public static readonly LINE_HEIGHT_CODE: number = 20;
  public static readonly LINE_HEIGHT_META: number = 18;

  // Aliases kept locked to the exact same 4 fp values so no OS/device float drift occurs
  public static readonly FONT_TITLE_RES: number = OrbitTokens.FONT_TITLE;
  public static readonly FONT_SUBTITLE_RES: number = OrbitTokens.FONT_SHEET_TITLE;
  public static readonly FONT_BODY_RES: number = OrbitTokens.FONT_BODY;
  public static readonly FONT_SUBHEAD_RES: number = OrbitTokens.FONT_SUBHEAD;
  public static readonly FONT_META_RES: number = OrbitTokens.FONT_META;
  public static readonly FONT_CAPTION_RES: number = OrbitTokens.FONT_META;

  public static readonly MAX_FONT_SCALE_CHROME: number = 1.45;
  public static readonly MAX_FONT_SCALE_BODY: number = 2.0;

  public static readonly FAMILY_MONO: string = 'monospace';

  // Compact Popup / Menu / Popover Metrics (aligned to ModelPickerSheet 34vp / 13fp density)
  public static readonly MENU_WIDTH_COMPACT: number = 168;
  public static readonly MENU_WIDTH_SIDEBAR: number = 200;
  public static readonly MENU_WIDTH_STANDARD: number = 232;
  public static readonly MENU_ITEM_HEIGHT: number = 34;
  public static readonly MENU_ITEM_MIN_HEIGHT: number = 34;
  public static readonly MENU_MAX_HEIGHT: number = 280;
  public static readonly MENU_ITEM_TWO_LINE_PAD_Y: number = 6;
  public static readonly MENU_CONTAINER_PADDING: number = 6;
  // Calibrated for native HarmonyOS 7 `MenuItemGroup({ header })` slots (which automatically apply
  // `12vp` horizontal inset and vertically center headers inside a `48vp` minimum slot height).
  public static readonly MENU_HEADER_TOP_FIRST_VP: number = 10;
  public static readonly MENU_HEADER_TOP_VP: number = 16;
  public static readonly MENU_HEADER_BOTTOM_VP: number = 4;
  public static readonly MENU_TELEMETRY_PAD_Y: number = 8;
  public static readonly MENU_ICON_SIZE: number = 14;
  public static readonly MENU_SYMBOL_SIZE: number = 15;
  public static readonly MENU_ICON_SLOT_SIZE: number = 16;
  public static readonly MENU_END_ICON_SIZE: number = 13;
  public static readonly SIDEBAR_SYMBOL_SIZE: number = 17;
  public static readonly SEARCH_SYMBOL_SIZE: number = 16;
  public static readonly SEARCH_CANCEL_SYMBOL_SIZE: number = 14;
  // Native HarmonyOS 7 floating header & popover menu metrics (4vp grid)
  public static readonly HEADER_MENU_ITEM_HEIGHT: number = 34;
  public static readonly HEADER_MENU_RADIUS: number = 20;
  public static readonly HEADER_BUTTON_GAP: number = 8;
  public static readonly HEADER_SYMBOL_SIZE: number = 21;
  public static readonly HEADER_FEATHER_TAIL_VP: number = 32;
  public static readonly LINE_HEIGHT_HEADER_TITLE: number = 21;
  public static readonly LINE_HEIGHT_HEADER_TITLE_LG: number = 26;
  public static readonly LINE_HEIGHT_HEADER_SUBTITLE: number = 16;

  // Orbital Quiet Precision 4vp Spatial Grid (2vp micro strictly for 2-line optical stacks & dense code rows)
  public static readonly SPACE_MICRO: number = 2;
  public static readonly SPACE_XS: number = 4;
  public static readonly SPACE_SM: number = 8;
  public static readonly SPACE_MD: number = 12;
  public static readonly SPACE_LG: number = 16;
  public static readonly SPACE_SECTION: number = 20;
  public static readonly SPACE_XL: number = 24;
  public static readonly SPACE_XXL: number = 32;

  // Canonical Motion & Gesture Durations (ms) aligned with docs/design/desktop-design-system.md
  public static readonly DUR_FAST: number = 110;
  public static readonly DUR_UI: number = 150;
  public static readonly DUR_DISCLOSURE: number = 180;
  public static readonly DUR_OVERLAY: number = 190;
  public static readonly DUR_PANEL: number = 240;
  public static readonly DUR_EXIT: number = 130;
  public static readonly LONG_PRESS_DURATION_MS: number = 300;

  // Quiet Precision Elevation Metrics (vp — scaled to px via UIContext/display density for ShadowOptions)
  public static readonly SHADOW_RAISED_RADIUS_VP: number = 8;
  public static readonly SHADOW_RAISED_OFFSET_Y_VP: number = 1;
  public static readonly SHADOW_DOCKED_RADIUS_LIGHT_VP: number = 10;
  public static readonly SHADOW_DOCKED_RADIUS_DARK_VP: number = 12;
  public static readonly SHADOW_DOCKED_OFFSET_Y_LIGHT_VP: number = 1;
  public static readonly SHADOW_DOCKED_OFFSET_Y_DARK_VP: number = 2;
  public static readonly SHADOW_FAB_RADIUS_LIGHT_VP: number = 14;
  public static readonly SHADOW_FAB_RADIUS_DARK_VP: number = 16;
  public static readonly SHADOW_FAB_OFFSET_Y_LIGHT_VP: number = 3;
  public static readonly SHADOW_FAB_OFFSET_Y_DARK_VP: number = 4;
  public static readonly SHADOW_POPOVER_RADIUS_VP: number = 16;
  public static readonly SHADOW_POPOVER_OFFSET_Y_VP: number = 6;

  // HarmonyOS Corner Radius Scale ($r('sys.float.corner_radius_level*'))
  public static readonly RADIUS_XS: Resource = $r('sys.float.corner_radius_level2');  // 4vp
  public static readonly RADIUS_SM: Resource = $r('sys.float.corner_radius_level4');  // 8vp
  public static readonly RADIUS_MD: Resource = $r('sys.float.corner_radius_level6');  // 12vp
  public static readonly RADIUS_LG: Resource = $r('sys.float.corner_radius_level8');  // 16vp
  public static readonly RADIUS_XL: Resource = $r('sys.float.corner_radius_level10'); // 20vp
  public static readonly RADIUS_XXL: Resource = $r('sys.float.corner_radius_level12'); // 24vp

  // Touch Targets & Control Metrics (strictly on 4vp grid)
  public static readonly CONTROL_PILL_SM: number = 28;
  public static readonly CONTROL_PILL_MD: number = 32;
  public static readonly CONTROL_SM: number = 36;
  public static readonly HIT_COMPACT: number = 40;
  public static readonly HIT_MIN: number = 48;
  public static readonly LIST_ROW_TWO_LINE_MIN: number = 56;
  public static readonly TOP_BAR_HEIGHT: number = 56;
  public static readonly DOT_SIZE: number = 6;
  public static readonly DOT_SIZE_LG: number = 8;
  public static readonly HAIRLINE: number = 0.5;

  // Multi-Form-Factor & Foldable Breakpoints
  public static readonly BP_FOLDABLE_MIN: number = 680;
  public static readonly BP_EXPANDED_MIN: number = 1024;
  public static readonly SIDEBAR_FOLD_WIDTH: number = 280;
  public static readonly STAGE_MAX_READING_WIDTH: number = 740;
  public static readonly DIFF_PANE_EXPANDED_WIDTH: number = 368;
}

/**
 * Orbital Quiet Precision (OKLCH 258° cool-slate neutral) semantic palette
 * backed by dual `base/` (Alabaster Paper) + `dark/` (Obsidian Graphite) `$r('app.color.*')`
 * resources so `configColorModeChangePerformanceInArkUI` switches Light/Dark atomically.
 */
export interface OrbitThemePalette {
  id: string;
  isDark: boolean;
  // 4-tier neutral surface elevation + grouped inset page backdrop
  recessed: ResourceColor;
  canvas: ResourceColor;
  groupedCanvas: ResourceColor;
  drawer: ResourceColor;
  elevated: ResourceColor;
  listCard: ResourceColor;
  overlay: ResourceColor;
  code: ResourceColor;
  inlineCodeBg: ResourceColor;
  mathCapsuleBg: ResourceColor;
  subtleSurface: ResourceColor;
  headerBtnPressed: ResourceColor;
  headerVeil96: ResourceColor;
  headerVeil84: ResourceColor;
  headerVeil56: ResourceColor;
  headerVeil22: ResourceColor;
  canvasTransparent: ResourceColor;
  userBubble: ResourceColor;
  // 4-tier ink hierarchy
  fgPrimary: ResourceColor;
  fgSecondary: ResourceColor;
  fgMuted: ResourceColor;
  fgFaint: ResourceColor;
  iconPrimary: ResourceColor;
  iconSecondary: ResourceColor;
  // Hairline progression
  hairline: ResourceColor;
  borderDefault: ResourceColor;
  borderStrong: ResourceColor;
  // Monochrome primary action
  accentPrimary: ResourceColor;
  accentPrimaryFill: ResourceColor;
  accentPrimarySoft: ResourceColor;
  onAccent: ResourceColor;
  // WCAG AA semantic signals
  statusDirect: ResourceColor;
  statusDirectSoft: ResourceColor;
  statusInfo: ResourceColor;
  statusInfoSoft: ResourceColor;
  statusRelay: ResourceColor;
  statusRelaySoft: ResourceColor;
  statusWarning: ResourceColor;
  statusWarningSoft: ResourceColor;
  statusDanger: ResourceColor;
  statusDangerSoft: ResourceColor;
  diffAddedBg: ResourceColor;
  diffRemovedBg: ResourceColor;
  terminalBg: ResourceColor;
  terminalFg: ResourceColor;
  unreadBadge: ResourceColor;
  scrim: ResourceColor;
  overlayPillBg: ResourceColor;
  tableStripe: ResourceColor;
  blockquoteBar: ResourceColor;
  shadowRaised: Resource;
  shadowDocked: Resource;
  shadowFab: Resource;
  shadowPopover: Resource;
  // Raw hex strings strictly for non-Resource APIs (drawing.ColorFilter / system bar tint)
  tintPrimaryHex: string;
  tintMutedHex: string;
  tintDirectHex: string;
  tintWarningHex: string;
  tintDangerHex: string;
  statusBarContentHex: string;
}

const SHARED_NATIVE_COLORS_LIGHT: OrbitThemePalette = {
  id: 'light',
  isDark: false,
  recessed: $r('app.color.orbit_surface_recessed'),
  canvas: $r('app.color.orbit_surface_base'),
  groupedCanvas: $r('app.color.orbit_surface_grouped'),
  drawer: $r('app.color.orbit_surface_base'),
  elevated: $r('app.color.orbit_surface_raised'),
  listCard: $r('app.color.orbit_surface_raised'),
  overlay: $r('app.color.orbit_surface_overlay'),
  code: $r('app.color.orbit_code_bg'),
  inlineCodeBg: $r('app.color.orbit_inline_code_bg'),
  mathCapsuleBg: $r('app.color.orbit_math_capsule_bg'),
  subtleSurface: $r('app.color.orbit_surface_subtle'),
  headerBtnPressed: $r('app.color.orbit_header_btn_pressed'),
  headerVeil96: $r('app.color.orbit_header_veil_96'),
  headerVeil84: $r('app.color.orbit_header_veil_84'),
  headerVeil56: $r('app.color.orbit_header_veil_56'),
  headerVeil22: $r('app.color.orbit_header_veil_22'),
  canvasTransparent: $r('app.color.orbit_surface_base_transparent'),
  userBubble: $r('app.color.orbit_surface_raised'),
  fgPrimary: $r('app.color.orbit_ink_primary'),
  fgSecondary: $r('app.color.orbit_ink_secondary'),
  fgMuted: $r('app.color.orbit_ink_tertiary'),
  fgFaint: $r('app.color.orbit_ink_faint'),
  iconPrimary: $r('app.color.orbit_ink_primary'),
  iconSecondary: $r('app.color.orbit_ink_secondary'),
  hairline: $r('app.color.orbit_border_subtle'),
  borderDefault: $r('app.color.orbit_border_default'),
  borderStrong: $r('app.color.orbit_border_strong'),
  accentPrimary: $r('app.color.orbit_brand'),
  accentPrimaryFill: $r('app.color.orbit_brand'),
  accentPrimarySoft: $r('app.color.orbit_accent_soft'),
  onAccent: $r('app.color.orbit_on_brand'),
  statusDirect: $r('app.color.orbit_status_direct'),
  statusDirectSoft: $r('app.color.orbit_status_direct_soft'),
  statusInfo: $r('app.color.orbit_status_info'),
  statusInfoSoft: $r('app.color.orbit_status_info_soft'),
  statusRelay: $r('app.color.orbit_status_relay'),
  statusRelaySoft: $r('app.color.orbit_status_relay_soft'),
  statusWarning: $r('app.color.orbit_status_warning'),
  statusWarningSoft: $r('app.color.orbit_status_warning_soft'),
  statusDanger: $r('app.color.orbit_status_danger'),
  statusDangerSoft: $r('app.color.orbit_status_danger_soft'),
  diffAddedBg: $r('app.color.orbit_diff_added_bg'),
  diffRemovedBg: $r('app.color.orbit_diff_removed_bg'),
  terminalBg: $r('app.color.orbit_terminal_bg'),
  terminalFg: $r('app.color.orbit_terminal_fg'),
  unreadBadge: $r('app.color.orbit_badge_unread'),
  scrim: $r('app.color.orbit_scrim'),
  overlayPillBg: $r('app.color.orbit_overlay_pill_bg'),
  tableStripe: $r('app.color.orbit_table_stripe'),
  blockquoteBar: $r('app.color.orbit_blockquote_bar'),
  shadowRaised: $r('app.color.orbit_shadow_raised'),
  shadowDocked: $r('app.color.orbit_shadow_docked'),
  shadowFab: $r('app.color.orbit_shadow_fab'),
  shadowPopover: $r('app.color.orbit_shadow_popover'),
  tintPrimaryHex: '#FF14161D',
  tintMutedHex: '#FF606678',
  tintDirectHex: '#FF0D6E4C',
  tintWarningHex: '#FF9A4407',
  tintDangerHex: '#FFB91C32',
  statusBarContentHex: '#14161D'
};

/**
 * Static zero-@Trace semantic color map backed by native dual-mode `$r('app.color.*')` resources.
 * Safe to read inside high-frequency `@ReusableV2` stage rows without registering thousands of
 * ArkUI V2 observation links on `store.palette`.
 */
export const ORBIT_COLOR: OrbitThemePalette = SHARED_NATIVE_COLORS_LIGHT;

const SHARED_NATIVE_COLORS_DARK: OrbitThemePalette = {
  id: 'dark',
  isDark: true,
  recessed: $r('app.color.orbit_surface_recessed'),
  canvas: $r('app.color.orbit_surface_base'),
  groupedCanvas: $r('app.color.orbit_surface_grouped'),
  drawer: $r('app.color.orbit_surface_base'),
  elevated: $r('app.color.orbit_surface_raised'),
  listCard: $r('app.color.orbit_surface_raised'),
  overlay: $r('app.color.orbit_surface_overlay'),
  code: $r('app.color.orbit_code_bg'),
  inlineCodeBg: $r('app.color.orbit_inline_code_bg'),
  mathCapsuleBg: $r('app.color.orbit_math_capsule_bg'),
  subtleSurface: $r('app.color.orbit_surface_subtle'),
  headerBtnPressed: $r('app.color.orbit_header_btn_pressed'),
  headerVeil96: $r('app.color.orbit_header_veil_96'),
  headerVeil84: $r('app.color.orbit_header_veil_84'),
  headerVeil56: $r('app.color.orbit_header_veil_56'),
  headerVeil22: $r('app.color.orbit_header_veil_22'),
  canvasTransparent: $r('app.color.orbit_surface_base_transparent'),
  userBubble: $r('app.color.orbit_surface_raised'),
  fgPrimary: $r('app.color.orbit_ink_primary'),
  fgSecondary: $r('app.color.orbit_ink_secondary'),
  fgMuted: $r('app.color.orbit_ink_tertiary'),
  fgFaint: $r('app.color.orbit_ink_faint'),
  iconPrimary: $r('app.color.orbit_ink_primary'),
  iconSecondary: $r('app.color.orbit_ink_secondary'),
  hairline: $r('app.color.orbit_border_subtle'),
  borderDefault: $r('app.color.orbit_border_default'),
  borderStrong: $r('app.color.orbit_border_strong'),
  accentPrimary: $r('app.color.orbit_brand'),
  accentPrimaryFill: $r('app.color.orbit_brand'),
  accentPrimarySoft: $r('app.color.orbit_accent_soft'),
  onAccent: $r('app.color.orbit_on_brand'),
  statusDirect: $r('app.color.orbit_status_direct'),
  statusDirectSoft: $r('app.color.orbit_status_direct_soft'),
  statusInfo: $r('app.color.orbit_status_info'),
  statusInfoSoft: $r('app.color.orbit_status_info_soft'),
  statusRelay: $r('app.color.orbit_status_relay'),
  statusRelaySoft: $r('app.color.orbit_status_relay_soft'),
  statusWarning: $r('app.color.orbit_status_warning'),
  statusWarningSoft: $r('app.color.orbit_status_warning_soft'),
  statusDanger: $r('app.color.orbit_status_danger'),
  statusDangerSoft: $r('app.color.orbit_status_danger_soft'),
  diffAddedBg: $r('app.color.orbit_diff_added_bg'),
  diffRemovedBg: $r('app.color.orbit_diff_removed_bg'),
  terminalBg: $r('app.color.orbit_terminal_bg'),
  terminalFg: $r('app.color.orbit_terminal_fg'),
  unreadBadge: $r('app.color.orbit_badge_unread'),
  scrim: $r('app.color.orbit_scrim'),
  overlayPillBg: $r('app.color.orbit_overlay_pill_bg'),
  tableStripe: $r('app.color.orbit_table_stripe'),
  blockquoteBar: $r('app.color.orbit_blockquote_bar'),
  shadowRaised: $r('app.color.orbit_shadow_raised'),
  shadowDocked: $r('app.color.orbit_shadow_docked'),
  shadowFab: $r('app.color.orbit_shadow_fab'),
  shadowPopover: $r('app.color.orbit_shadow_popover'),
  tintPrimaryHex: '#FFF1F2F7',
  tintMutedHex: '#FF9197AB',
  tintDirectHex: '#FF3ED598',
  tintWarningHex: '#FFF5B749',
  tintDangerHex: '#FFF87171',
  statusBarContentHex: '#F1F2F7'
};

export const LIGHT_PALETTE: OrbitThemePalette = SHARED_NATIVE_COLORS_LIGHT;
export const DARK_PALETTE: OrbitThemePalette = SHARED_NATIVE_COLORS_DARK;

export function resolveOrbitPalette(themeMode: string, systemIsDark: boolean): OrbitThemePalette {
  if (themeMode === 'light') {
    return LIGHT_PALETTE;
  }
  if (themeMode === 'dark') {
    return DARK_PALETTE;
  }
  return systemIsDark ? DARK_PALETTE : LIGHT_PALETTE;
}

export function orbitSwitchPointColor(isOn: boolean): ResourceColor {
  return isOn ? ORBIT_COLOR.onAccent : $r('app.color.orbit_switch_knob');
}

// Centralized ArkUI V2 AttributeModifiers

export class OrbitTextModifier implements AttributeModifier<TextAttribute> {
  private readonly sizeFp: number;
  private readonly color: ResourceColor;
  private readonly weight: FontWeight;
  private readonly mono: boolean;
  private readonly maxScale: number;
  private readonly lineHeightVp: number;

  constructor(
    sizeFp: number,
    color: ResourceColor,
    weight: FontWeight,
    mono: boolean = false,
    maxScale: number = OrbitTokens.MAX_FONT_SCALE_BODY,
    lineHeightVp: number = 0
  ) {
    this.sizeFp = sizeFp;
    this.color = color;
    this.weight = weight;
    this.mono = mono;
    this.maxScale = maxScale;
    this.lineHeightVp = lineHeightVp;
  }

  applyNormalAttribute(instance: TextAttribute): void {
    instance.fontSize(this.sizeFp);
    instance.fontWeight(this.weight);
    instance.fontColor(this.color);
    instance.maxFontScale(this.maxScale);
    if (this.lineHeightVp > 0) {
      instance.lineHeight(this.lineHeightVp);
    }
    if (this.mono) {
      instance.fontFamily(OrbitTokens.FAMILY_MONO);
    }
  }
}

export class OrbitButtonModifier implements AttributeModifier<ButtonAttribute> {
  private readonly sizeFp: number;
  private readonly fgColor: ResourceColor;
  private readonly bgColor: ResourceColor;

  constructor(sizeFp: number, fgColor: ResourceColor, bgColor: ResourceColor) {
    this.sizeFp = sizeFp;
    this.fgColor = fgColor;
    this.bgColor = bgColor;
  }

  applyNormalAttribute(instance: ButtonAttribute): void {
    if (this.sizeFp <= OrbitTokens.FONT_META) {
      instance.controlSize(ControlSize.SMALL);
    }
    instance.fontSize(this.sizeFp);
    instance.fontWeight(FontWeight.Medium);
    instance.fontColor(this.fgColor);
    instance.backgroundColor(this.bgColor);
    instance.maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME);
    instance.stateEffect(true);
  }
}

export class OrbitInputModifier implements AttributeModifier<TextInputAttribute> {
  private readonly sizeFp: number;
  private readonly fgColor: ResourceColor;
  private readonly placeholderColor: ResourceColor;
  private readonly bgColor: ResourceColor;
  private readonly mono: boolean;

  constructor(
    sizeFp: number,
    fgColor: ResourceColor,
    placeholderColor: ResourceColor,
    bgColor: ResourceColor,
    mono: boolean = false
  ) {
    this.sizeFp = sizeFp;
    this.fgColor = fgColor;
    this.placeholderColor = placeholderColor;
    this.bgColor = bgColor;
    this.mono = mono;
  }

  applyNormalAttribute(instance: TextInputAttribute): void {
    instance.fontSize(this.sizeFp);
    instance.fontColor(this.fgColor);
    instance.placeholderColor(this.placeholderColor);
    instance.placeholderFont({ size: this.sizeFp });
    instance.backgroundColor(this.bgColor);
    instance.maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME);
    instance.keyboardAppearance(KeyboardAppearance.IMMERSIVE);
    if (this.mono) {
      instance.fontFamily(OrbitTokens.FAMILY_MONO);
    }
  }
}

export class OrbitComposerAreaModifier implements AttributeModifier<TextAreaAttribute> {
  private readonly fgColor: ResourceColor;
  private readonly placeholderColor: ResourceColor;

  constructor(fgColor: ResourceColor, placeholderColor: ResourceColor) {
    this.fgColor = fgColor;
    this.placeholderColor = placeholderColor;
  }

  applyNormalAttribute(instance: TextAreaAttribute): void {
    instance.fontSize(OrbitTokens.FONT_BODY);
    instance.fontColor(this.fgColor);
    instance.placeholderColor(this.placeholderColor);
    instance.placeholderFont({ size: OrbitTokens.FONT_BODY });
    instance.backgroundColor(Color.Transparent);
    instance.maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY);
    instance.keyboardAppearance(KeyboardAppearance.IMMERSIVE);
  }
}

export class OrbitMenuModifier implements AttributeModifier<MenuAttribute> {
  private readonly menuWidth: number;
  private readonly fgColor: ResourceColor;
  private readonly dividerColor: ResourceColor;

  constructor(menuWidth: number, fgColor: ResourceColor, dividerColor: ResourceColor) {
    this.menuWidth = menuWidth;
    this.fgColor = fgColor;
    this.dividerColor = dividerColor;
  }

  applyNormalAttribute(instance: MenuAttribute): void {
    const r = OrbitTokens.HEADER_MENU_RADIUS;
    instance.width(this.menuWidth);
    instance.radius({ topLeft: r, topRight: r, bottomLeft: r, bottomRight: r });
    instance.padding(OrbitTokens.MENU_CONTAINER_PADDING);
    instance.font({ size: 13, weight: FontWeight.Normal });
    instance.fontColor(this.fgColor);
    instance.menuItemGroupDivider({
      strokeWidth: LengthMetrics.vp(OrbitTokens.HAIRLINE),
      color: this.dividerColor,
      startMargin: LengthMetrics.vp(OrbitTokens.SPACE_MD),
      endMargin: LengthMetrics.vp(OrbitTokens.SPACE_MD)
    });
  }
}

const COMPACT_MENU_MOD_CACHE: Map<string, OrbitMenuModifier> =
  new Map<string, OrbitMenuModifier>();

export function orbitCompactMenu(
  palette: OrbitThemePalette,
  menuWidth: number = OrbitTokens.MENU_WIDTH_COMPACT
): OrbitMenuModifier {
  const key = `${menuWidth}|${colorCacheKey(palette.fgPrimary)}|${colorCacheKey(palette.hairline)}`;
  const hit = COMPACT_MENU_MOD_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const mod = new OrbitMenuModifier(menuWidth, palette.fgPrimary, palette.hairline);
  if (COMPACT_MENU_MOD_CACHE.size < 64) {
    COMPACT_MENU_MOD_CACHE.set(key, mod);
  }
  return mod;
}

export class OrbitNativeHeaderMenuModifier implements AttributeModifier<MenuAttribute> {
  private readonly menuWidth: number;
  private readonly fgColor: ResourceColor;
  private readonly dividerColor: ResourceColor;

  constructor(menuWidth: number, fgColor: ResourceColor, dividerColor: ResourceColor) {
    this.menuWidth = menuWidth;
    this.fgColor = fgColor;
    this.dividerColor = dividerColor;
  }

  applyNormalAttribute(instance: MenuAttribute): void {
    const r = OrbitTokens.HEADER_MENU_RADIUS;
    instance.width(this.menuWidth);
    instance.radius({ topLeft: r, topRight: r, bottomLeft: r, bottomRight: r });
    instance.padding(OrbitTokens.MENU_CONTAINER_PADDING);
    instance.font({ size: 13, weight: FontWeight.Normal });
    instance.fontColor(this.fgColor);
    instance.menuItemGroupDivider({
      strokeWidth: LengthMetrics.vp(OrbitTokens.HAIRLINE),
      color: this.dividerColor,
      startMargin: LengthMetrics.vp(OrbitTokens.SPACE_MD),
      endMargin: LengthMetrics.vp(OrbitTokens.SPACE_MD)
    });
  }
}

const NATIVE_HEADER_MENU_MOD_CACHE: Map<string, OrbitNativeHeaderMenuModifier> =
  new Map<string, OrbitNativeHeaderMenuModifier>();

export function orbitNativeHeaderMenu(
  palette: OrbitThemePalette,
  menuWidth: number = OrbitTokens.MENU_WIDTH_STANDARD
): OrbitNativeHeaderMenuModifier {
  const key = `${menuWidth}|${colorCacheKey(palette.fgPrimary)}|${colorCacheKey(palette.hairline)}`;
  const hit = NATIVE_HEADER_MENU_MOD_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const mod = new OrbitNativeHeaderMenuModifier(menuWidth, palette.fgPrimary, palette.hairline);
  if (NATIVE_HEADER_MENU_MOD_CACHE.size < 64) {
    NATIVE_HEADER_MENU_MOD_CACHE.set(key, mod);
  }
  return mod;
}

export class OrbitNativeHeaderMenuItemModifier implements AttributeModifier<MenuItemAttribute> {
  constructor(_fixedHeight: boolean = false) {
    // Rely strictly on minHeight so 2-line wrapped labels and 1.45x scaled text never clip.
  }

  applyNormalAttribute(instance: MenuItemAttribute): void {
    instance.padding(0);
    instance.constraintSize({ minHeight: OrbitTokens.HEADER_MENU_ITEM_HEIGHT });
  }
}

const NATIVE_HEADER_MENU_ITEM_MOD: OrbitNativeHeaderMenuItemModifier =
  new OrbitNativeHeaderMenuItemModifier(false);

export function orbitNativeHeaderMenuItem(
  _fixedHeight: boolean = false
): OrbitNativeHeaderMenuItemModifier {
  return NATIVE_HEADER_MENU_ITEM_MOD;
}

/**
 * Shared HarmonyOS 7 native popover `MenuOptions` aligned 1:1 with the conversation Header
 * (`20vp` `corner_radius_level10`, `COMPONENT_ULTRA_THICK` system blur, `6vp` vertical offset).
 */
export function orbitNativeMenuOptions(
  placement: Placement = Placement.BottomRight,
  hapticFeedbackMode: HapticFeedbackMode = HapticFeedbackMode.AUTO,
  onClose?: () => void
): MenuOptions {
  const opensUpward =
    placement === Placement.Top ||
    placement === Placement.TopLeft ||
    placement === Placement.TopRight;
  const opts: MenuOptions = {
    placement: placement,
    offset: { x: 0, y: opensUpward ? -6 : 6 },
    enableArrow: false,
    borderRadius: $r('sys.float.corner_radius_level10'),
    backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
    hapticFeedbackMode: hapticFeedbackMode
  };
  if (onClose !== undefined) {
    let closed = false;
    const closeOnce = (): void => {
      if (closed) {
        return;
      }
      closed = true;
      onClose();
    };
    opts.aboutToAppear = (): void => {
      closed = false;
    };
    opts.aboutToDisappear = closeOnce;
    opts.onDisappear = closeOnce;
  }
  return opts;
}

/**
 * Shared HarmonyOS 7 native long-press `ContextMenuOptions` with rounded snapshot preview,
 * `20vp` menu corner radius, and `COMPONENT_ULTRA_THICK` system blur.
 */
export function orbitNativeContextMenuOptions(
  onClose: () => void,
  previewRadius: Length = OrbitTokens.RADIUS_MD
): ContextMenuOptions {
  let closed = false;
  const closeOnce = (): void => {
    if (closed) {
      return;
    }
    closed = true;
    onClose();
  };
  return {
    preview: MenuPreviewMode.IMAGE,
    previewBorderRadius: previewRadius,
    borderRadius: $r('sys.float.corner_radius_level10'),
    backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
    hapticFeedbackMode: HapticFeedbackMode.AUTO,
    aboutToAppear: (): void => {
      closed = false;
    },
    aboutToDisappear: closeOnce,
    onDisappear: closeOnce
  };
}

let cachedImmersiveSupport: boolean | null = null;
let cachedHeaderButtonMaterial: uiMaterial.Material | null = null;

/**
 * Probes HarmonyOS 7+ (API 26) `uiMaterial.isImmersiveMaterialSupported()` once per process,
 * safely returning `false` on devices/environments where immersive material is unavailable.
 */
export function isOrbitImmersiveMaterialSupported(): boolean {
  if (cachedImmersiveSupport !== null) {
    return cachedImmersiveSupport;
  }
  try {
    cachedImmersiveSupport = uiMaterial.isImmersiveMaterialSupported() === true;
    const info = uiMaterial.getMaterialInfo();
    const level = uiMaterial.getGlobalMaterialLevel();
    orbitLogInfo(
      'OrbitTokens',
      `uiMaterial supported=${cachedImmersiveSupport} state=${info.state} level=${level}`
    );
  } catch (err) {
    orbitLogWarn('OrbitTokens', 'isImmersiveMaterialSupported failed', err as Object);
    cachedImmersiveSupport = false;
  }
  return cachedImmersiveSupport;
}

/**
 * Shared HarmonyOS 7+ interactive circular header-button material.
 * Per ArkUI `CommonMethod.systemMaterial` contract, callers must NOT chain `backgroundColor`,
 * `border`, or `shadow` onto nodes using this material so the native specular rim and soft
 * drop shadow render intact. Returns `undefined` when unsupported (fallback to `subtleSurface`).
 */
export function orbitHeaderButtonMaterial(): uiMaterial.Material | undefined {
  if (!isOrbitImmersiveMaterialSupported()) {
    return undefined;
  }
  if (cachedHeaderButtonMaterial === null) {
    try {
      cachedHeaderButtonMaterial = new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.REGULAR,
        applyShadow: true,
        interactive: true
      });
    } catch (err) {
      orbitLogWarn('OrbitTokens', 'Failed to construct ImmersiveMaterial', err as Object);
      cachedImmersiveSupport = false;
      return undefined;
    }
  }
  return cachedHeaderButtonMaterial;
}

export class OrbitMenuCustomItemModifier implements AttributeModifier<MenuItemAttribute> {
  constructor(_fixedCompactHeight: boolean = false) {
    // Rely strictly on minHeight so 2-line wrapped labels and 1.45x scaled text never clip.
  }

  applyNormalAttribute(instance: MenuItemAttribute): void {
    instance.padding(0);
    instance.constraintSize({ minHeight: OrbitTokens.MENU_ITEM_MIN_HEIGHT });
  }
}

const MENU_CUSTOM_ITEM_MOD: OrbitMenuCustomItemModifier =
  new OrbitMenuCustomItemModifier(false);

export function orbitMenuCustomItem(
  _fixedCompactHeight: boolean = false
): OrbitMenuCustomItemModifier {
  return MENU_CUSTOM_ITEM_MOD;
}

export class OrbitSearchIconModifier implements AttributeModifier<SearchAttribute> {
  private readonly searchGlyph: SymbolGlyphModifier;
  private readonly cancelGlyph: SymbolGlyphModifier;

  constructor(iconColor: ResourceColor) {
    const searchGlyph: SymbolGlyphModifier = new SymbolGlyphModifier($r('sys.symbol.magnifyingglass'));
    searchGlyph.fontSize(OrbitTokens.SEARCH_SYMBOL_SIZE);
    searchGlyph.fontColor([iconColor]);
    searchGlyph.renderingStrategy(SymbolRenderingStrategy.SINGLE);
    this.searchGlyph = searchGlyph;

    const cancelGlyph: SymbolGlyphModifier = new SymbolGlyphModifier($r('sys.symbol.xmark'));
    cancelGlyph.fontSize(OrbitTokens.SEARCH_CANCEL_SYMBOL_SIZE);
    cancelGlyph.fontColor([iconColor]);
    cancelGlyph.renderingStrategy(SymbolRenderingStrategy.SINGLE);
    this.cancelGlyph = cancelGlyph;
  }

  applyNormalAttribute(instance: SearchAttribute): void {
    instance.searchIcon(this.searchGlyph);
    instance.cancelButton({
      style: CancelButtonStyle.INPUT,
      icon: this.cancelGlyph
    });
    instance.keyboardAppearance(KeyboardAppearance.IMMERSIVE);
  }
}

const SEARCH_ICON_MOD_CACHE: Map<string, OrbitSearchIconModifier> =
  new Map<string, OrbitSearchIconModifier>();

export function orbitSearchIcons(palette: OrbitThemePalette): OrbitSearchIconModifier {
  const key = colorCacheKey(palette.fgMuted);
  const hit = SEARCH_ICON_MOD_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const mod = new OrbitSearchIconModifier(palette.fgMuted);
  if (SEARCH_ICON_MOD_CACHE.size < 32) {
    SEARCH_ICON_MOD_CACHE.set(key, mod);
  }
  return mod;
}

/**
 * Zero-rerender ArkUI V2 polymorphic press background modifier for interactive list/nav rows.
 * Uses native `applyPressedAttribute` so press highlight responds immediately and cancels
 * cleanly during scroll drags without triggering ArkTS component updates.
 */
export class OrbitInteractiveRowModifier implements AttributeModifier<CommonAttribute> {
  private readonly normalBg: ResourceColor;
  private readonly pressedBg: ResourceColor;
  private readonly interactive: boolean;

  constructor(normalBg: ResourceColor, pressedBg: ResourceColor, interactive: boolean = true) {
    this.normalBg = normalBg;
    this.pressedBg = pressedBg;
    this.interactive = interactive;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    instance.backgroundColor(this.normalBg);
  }

  applyPressedAttribute(instance: CommonAttribute): void {
    instance.backgroundColor(this.interactive ? this.pressedBg : this.normalBg);
  }
}

const ROW_BG_MOD_CACHE: Map<string, OrbitInteractiveRowModifier> =
  new Map<string, OrbitInteractiveRowModifier>();

export function orbitInteractiveRowBg(
  normalBg: ResourceColor,
  pressedBg: ResourceColor,
  interactive: boolean = true
): OrbitInteractiveRowModifier {
  const key = `${colorCacheKey(normalBg)}|${colorCacheKey(pressedBg)}|${interactive ? 1 : 0}`;
  const hit = ROW_BG_MOD_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const mod = new OrbitInteractiveRowModifier(normalBg, pressedBg, interactive);
  if (ROW_BG_MOD_CACHE.size < 64) {
    ROW_BG_MOD_CACHE.set(key, mod);
  }
  return mod;
}

export class OrbitSurfaceModifier implements AttributeModifier<CommonAttribute> {
  private readonly bg: ResourceColor;
  private readonly borderCol: ResourceColor;
  private readonly borderWidth: number;
  private readonly shadowStyle?: ShadowOptions | ShadowStyle;

  constructor(
    bg: ResourceColor,
    borderCol: ResourceColor,
    borderWidth: number = OrbitTokens.HAIRLINE,
    shadowStyle?: ShadowOptions | ShadowStyle
  ) {
    this.bg = bg;
    this.borderCol = borderCol;
    this.borderWidth = borderWidth;
    this.shadowStyle = shadowStyle;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    instance.backgroundColor(this.bg);
    if (this.borderWidth > 0) {
      instance.border({ width: this.borderWidth, color: this.borderCol });
    }
    if (this.shadowStyle !== undefined) {
      instance.shadow(this.shadowStyle);
    }
  }
}

const textModifierCache: Map<string, OrbitTextModifier> = new Map<string, OrbitTextModifier>();

function cachedTextMod(
  tierKey: string,
  sizeFp: number,
  color: ResourceColor,
  weight: FontWeight,
  mono: boolean,
  maxScale: number,
  lineHeightVp: number = 0
): OrbitTextModifier {
  const colorKey = colorCacheKey(color);
  const key = `${tierKey}|${colorKey}|${weight}|${mono ? 1 : 0}|${maxScale}|${lineHeightVp}`;
  const existing = textModifierCache.get(key);
  if (existing !== undefined) {
    return existing;
  }
  const mod = new OrbitTextModifier(sizeFp, color, weight, mono, maxScale, lineHeightVp);
  if (textModifierCache.size < 256) {
    textModifierCache.set(key, mod);
  }
  return mod;
}

export function orbitTextTitle(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Bold
): OrbitTextModifier {
  return cachedTextMod('title', OrbitTokens.FONT_TITLE, color, weight, false, OrbitTokens.MAX_FONT_SCALE_CHROME);
}

export function orbitTextHeaderTitle(
  color: ResourceColor,
  singleLine: boolean = false
): OrbitTextModifier {
  return cachedTextMod(
    singleLine ? 'header_title_lg' : 'header_title',
    singleLine ? OrbitTokens.FONT_TITLE : OrbitTokens.FONT_SHEET_TITLE,
    color,
    FontWeight.Bold,
    false,
    OrbitTokens.MAX_FONT_SCALE_CHROME,
    singleLine ? OrbitTokens.LINE_HEIGHT_HEADER_TITLE_LG : OrbitTokens.LINE_HEIGHT_HEADER_TITLE
  );
}

export function orbitTextHeaderSubtitle(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Normal
): OrbitTextModifier {
  return cachedTextMod(
    'header_subtitle',
    OrbitTokens.FONT_META,
    color,
    weight,
    false,
    OrbitTokens.MAX_FONT_SCALE_CHROME,
    OrbitTokens.LINE_HEIGHT_HEADER_SUBTITLE
  );
}

export function orbitTextSheetTitle(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Bold
): OrbitTextModifier {
  return cachedTextMod(
    'sheet_title',
    OrbitTokens.FONT_SHEET_TITLE,
    color,
    weight,
    false,
    OrbitTokens.MAX_FONT_SCALE_CHROME
  );
}

export function orbitTextSubtitle(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Medium
): OrbitTextModifier {
  return cachedTextMod(
    'subtitle',
    OrbitTokens.FONT_SHEET_TITLE,
    color,
    weight,
    false,
    OrbitTokens.MAX_FONT_SCALE_CHROME
  );
}

export function orbitTextBody(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Normal
): OrbitTextModifier {
  return cachedTextMod(
    'body',
    OrbitTokens.FONT_BODY,
    color,
    weight,
    false,
    OrbitTokens.MAX_FONT_SCALE_BODY,
    OrbitTokens.LINE_HEIGHT_PROSE
  );
}

export function orbitTextSubhead(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Normal
): OrbitTextModifier {
  return cachedTextMod('subhead', OrbitTokens.FONT_SUBHEAD, color, weight, false, OrbitTokens.MAX_FONT_SCALE_CHROME);
}

export function orbitTextMeta(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Normal
): OrbitTextModifier {
  return cachedTextMod('meta', OrbitTokens.FONT_META, color, weight, false, OrbitTokens.MAX_FONT_SCALE_CHROME);
}

export function orbitTextCaption(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Normal
): OrbitTextModifier {
  return cachedTextMod('caption', OrbitTokens.FONT_META, color, weight, false, OrbitTokens.MAX_FONT_SCALE_CHROME);
}

export function orbitTextMono(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Normal
): OrbitTextModifier {
  return cachedTextMod('mono', OrbitTokens.FONT_META, color, weight, true, OrbitTokens.MAX_FONT_SCALE_BODY);
}

const SPAN_FONT_CACHE: Map<string, Font> = new Map<string, Font>();
const BUTTON_MOD_CACHE: Map<string, OrbitButtonModifier> = new Map<string, OrbitButtonModifier>();

function cachedSpanFont(
  bucket: string,
  size: number,
  weight: FontWeight,
  italic: boolean,
  mono: boolean
): Font {
  const key = `${bucket}_${size}_${weight}_${italic ? 1 : 0}_${mono ? 1 : 0}`;
  const hit = SPAN_FONT_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const font: Font = mono
    ? {
        size: size,
        weight: weight,
        family: OrbitTokens.FAMILY_MONO,
        style: italic ? FontStyle.Italic : FontStyle.Normal
      }
    : {
        size: size,
        weight: weight,
        style: italic ? FontStyle.Italic : FontStyle.Normal
      };
  if (SPAN_FONT_CACHE.size < 128) {
    SPAN_FONT_CACHE.set(key, font);
  }
  return font;
}

export function orbitSpanHeadingFont(level: number): Font {
  // Keeps active Conversation Stage strictly within 3 sizes: 16fp (H1/H2) / 14fp (H3+, body, UI) / 12fp (meta, code)
  const size = level <= 2 ? OrbitTokens.FONT_SHEET_TITLE : OrbitTokens.FONT_BODY;
  const weight = level <= 3 ? FontWeight.Bold : FontWeight.Medium;
  return cachedSpanFont('heading', size, weight, false, false);
}

export function orbitSpanBodyFont(
  weight: FontWeight = FontWeight.Normal,
  italic: boolean = false
): Font {
  return cachedSpanFont('body', OrbitTokens.FONT_BODY, weight, italic, false);
}

export function orbitSpanSubheadFont(
  weight: FontWeight = FontWeight.Normal,
  italic: boolean = false
): Font {
  return cachedSpanFont('subhead', OrbitTokens.FONT_SUBHEAD, weight, italic, false);
}

export function orbitSpanMetaFont(
  weight: FontWeight = FontWeight.Normal,
  italic: boolean = false
): Font {
  return cachedSpanFont('meta', OrbitTokens.FONT_META, weight, italic, false);
}

export function orbitSpanMonoFont(
  weight: FontWeight = FontWeight.Normal,
  italic: boolean = false
): Font {
  return cachedSpanFont('mono', OrbitTokens.FONT_META, weight, italic, true);
}

function cachedButtonMod(
  size: number,
  fgColor: ResourceColor,
  bgColor: ResourceColor
): OrbitButtonModifier {
  const key = `${size}|${colorCacheKey(fgColor)}|${colorCacheKey(bgColor)}`;
  const hit = BUTTON_MOD_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const mod = new OrbitButtonModifier(size, fgColor, bgColor);
  if (BUTTON_MOD_CACHE.size < 256) {
    BUTTON_MOD_CACHE.set(key, mod);
  }
  return mod;
}

export function orbitButtonSubhead(
  fgColor: ResourceColor,
  bgColor: ResourceColor
): OrbitButtonModifier {
  return cachedButtonMod(OrbitTokens.FONT_SUBHEAD, fgColor, bgColor);
}

export function orbitButtonMeta(
  fgColor: ResourceColor,
  bgColor: ResourceColor
): OrbitButtonModifier {
  return cachedButtonMod(OrbitTokens.FONT_META, fgColor, bgColor);
}

const INPUT_MOD_CACHE: Map<string, OrbitInputModifier> = new Map<string, OrbitInputModifier>();

function cachedInputMod(
  sizeFp: number,
  fgColor: ResourceColor,
  placeholderColor: ResourceColor,
  bgColor: ResourceColor,
  mono: boolean
): OrbitInputModifier {
  const key = `${sizeFp}|${colorCacheKey(fgColor)}|${colorCacheKey(placeholderColor)}|${colorCacheKey(bgColor)}|${mono ? 1 : 0}`;
  const hit = INPUT_MOD_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const mod = new OrbitInputModifier(sizeFp, fgColor, placeholderColor, bgColor, mono);
  if (INPUT_MOD_CACHE.size < 128) {
    INPUT_MOD_CACHE.set(key, mod);
  }
  return mod;
}

export function orbitInputSubhead(
  fgColor: ResourceColor,
  placeholderColor: ResourceColor,
  bgColor: ResourceColor
): OrbitInputModifier {
  return cachedInputMod(OrbitTokens.FONT_SUBHEAD, fgColor, placeholderColor, bgColor, false);
}

export function orbitInputMono(
  fgColor: ResourceColor,
  placeholderColor: ResourceColor,
  bgColor: ResourceColor
): OrbitInputModifier {
  return cachedInputMod(OrbitTokens.FONT_META, fgColor, placeholderColor, bgColor, true);
}

const COMPOSER_AREA_MOD_CACHE: Map<string, OrbitComposerAreaModifier> =
  new Map<string, OrbitComposerAreaModifier>();

export function orbitComposerArea(
  fgColor: ResourceColor,
  placeholderColor: ResourceColor
): OrbitComposerAreaModifier {
  const key = `${colorCacheKey(fgColor)}|${colorCacheKey(placeholderColor)}`;
  const hit = COMPOSER_AREA_MOD_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const mod = new OrbitComposerAreaModifier(fgColor, placeholderColor);
  if (COMPOSER_AREA_MOD_CACHE.size < 32) {
    COMPOSER_AREA_MOD_CACHE.set(key, mod);
  }
  return mod;
}

export const ORBIT_SHEET_NESTED_SCROLL: NestedScrollOptions = {
  scrollForward: NestedScrollMode.PARENT_FIRST,
  scrollBackward: NestedScrollMode.SELF_FIRST
};

// Keeps vertical scrolling & overscroll strictly inside sheet-hosted lists (e.g. Subagent Crew
// & transcript views) so scrolling to top or swiping a short list never accidentally dismisses
// the parent single-detent `bindSheet`. Users can still drag the top drag bar / header to dismiss.
export const ORBIT_SHEET_CONTAINED_SCROLL: NestedScrollOptions = {
  scrollForward: NestedScrollMode.SELF_ONLY,
  scrollBackward: NestedScrollMode.SELF_ONLY
};

// Keeps inline Settings & card capsule pills sleek (`28vp` / `32vp`) while expanding vertical
// touch response up to `>= 40vp` (`HIT_COMPACT`).
export const ORBIT_INLINE_PILL_HIT_REGIONS: Array<Rectangle> = [
  { x: 0, y: 0, width: '100%', height: '100%' },
  { x: 0, y: -OrbitTokens.SPACE_XS, width: '100%', height: OrbitTokens.HIT_COMPACT }
];

const SURFACE_MOD_CACHE: Map<string, OrbitSurfaceModifier> =
  new Map<string, OrbitSurfaceModifier>();

export function orbitSurface(
  bg: ResourceColor,
  borderCol: ResourceColor = $r('app.color.orbit_border_subtle'),
  borderWidth: number = OrbitTokens.HAIRLINE,
  shadowStyle?: ShadowOptions | ShadowStyle
): OrbitSurfaceModifier {
  const key = `${colorCacheKey(bg)}|${colorCacheKey(borderCol)}|${borderWidth}|${shadowCacheKey(shadowStyle)}`;
  const hit = SURFACE_MOD_CACHE.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const mod = new OrbitSurfaceModifier(bg, borderCol, borderWidth, shadowStyle);
  if (SURFACE_MOD_CACHE.size < 128) {
    SURFACE_MOD_CACHE.set(key, mod);
  }
  return mod;
}

const ORBIT_LOCKFILE_NAMES: string[] = [
  'cargo.lock', 'package-lock.json', 'pnpm-lock.yaml', 'yarn.lock',
  'bun.lock', 'bun.lockb', 'flake.lock', 'poetry.lock', 'uv.lock', 'oh-package-lock.json5'
];

const ORBIT_CODE_EXTS: string[] = [
  'rs', 'ts', 'tsx', 'ets', 'js', 'jsx', 'mjs', 'cjs', 'py', 'go', 'swift',
  'kt', 'kts', 'java', 'c', 'h', 'cc', 'cpp', 'hpp', 'cs', 'rb', 'php', 'lua',
  'zig', 'nix', 'proto', 'graphql', 'gql', 'css', 'scss', 'less', 'html', 'vue', 'svelte'
];

export function resolveSemanticFileSymbol(basename: string): OrbitSymbolSource {
  const lower = basename.trim().toLowerCase();
  if (ORBIT_LOCKFILE_NAMES.includes(lower) || lower.endsWith('.lock')) {
    return $r('sys.symbol.lock');
  }
  if (
    lower === 'dockerfile' ||
    lower.startsWith('dockerfile.') ||
    lower.startsWith('.env') ||
    lower.includes('.config.')
  ) {
    return OrbitGlyph.FILE_COG;
  }
  if (lower === 'makefile' || lower === 'justfile') {
    return OrbitGlyph.TERMINAL_SQUARE;
  }
  if (lower === 'license' || lower.startsWith('readme') || lower.startsWith('changelog')) {
    return $r('sys.symbol.doc_text');
  }
  const dotIdx = lower.lastIndexOf('.');
  const ext = dotIdx >= 0 ? lower.substring(dotIdx + 1) : '';
  if (ext === 'toml' || ext === 'yaml' || ext === 'yml' || ext === 'ini' || ext === 'conf' || ext === 'json5') {
    return OrbitGlyph.FILE_COG;
  }
  if (ext === 'sh' || ext === 'zsh' || ext === 'bash' || ext === 'fish' || ext === 'ps1') {
    return OrbitGlyph.TERMINAL_SQUARE;
  }
  if (ext === 'json' || ext === 'jsonc' || ext === 'jsonl') {
    return OrbitGlyph.FILE_JSON;
  }
  if (ext === 'md' || ext === 'mdx' || ext === 'txt' || ext === 'rst') {
    return $r('sys.symbol.doc_text');
  }
  if (
    ext === 'png' || ext === 'jpg' || ext === 'jpeg' || ext === 'webp' ||
    ext === 'gif' || ext === 'svg' || ext === 'ico' || ext === 'bmp' || ext === 'heic'
  ) {
    return $r('sys.symbol.picture');
  }
  if (ext === 'mp4' || ext === 'mov' || ext === 'webm' || ext === 'mkv' || ext === 'avi') {
    return OrbitGlyph.FILM;
  }
  if (ext === 'mp3' || ext === 'wav' || ext === 'm4a' || ext === 'flac' || ext === 'ogg' || ext === 'aac') {
    return OrbitGlyph.MUSIC;
  }
  if (ext === 'sql' || ext === 'sqlite' || ext === 'db') {
    return OrbitGlyph.DATABASE;
  }
  if (ORBIT_CODE_EXTS.includes(ext)) {
    return OrbitGlyph.FILE_CODE;
  }
  return $r('sys.symbol.doc_plaintext');
}
