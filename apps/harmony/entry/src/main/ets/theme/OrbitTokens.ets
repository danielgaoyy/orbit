import { ColorMetrics, CustomColors, CustomTheme, LengthMetrics, SymbolGlyphModifier } from '@kit.ArkUI';
import { common2D, drawing } from '@kit.ArkGraphics2D';
import { orbitLogWarn } from '../model/OrbitLogger';

class OrbitCustomColors implements CustomColors {
  public brand: ResourceColor = $r('app.color.orbit_brand');
  public fontEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public iconEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public iconSubEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public backgroundEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public compBackgroundEmphasize: ResourceColor = $r('app.color.orbit_brand');
  public compEmphasizeSecondary: ResourceColor = $r('app.color.orbit_accent_soft');
  public compEmphasizeTertiary: ResourceColor = $r('app.color.orbit_accent_soft');
  public fontOnPrimary: ResourceColor = $r('app.color.orbit_on_brand');
  public iconOnPrimary: ResourceColor = $r('app.color.orbit_on_brand');
  public interactiveFocus: ResourceColor = $r('app.color.orbit_brand');
  public interactiveActive: ResourceColor = $r('app.color.orbit_brand');
}

class OrbitBrandTheme implements CustomTheme {
  public colors: CustomColors = new OrbitCustomColors();
}

export const ORBIT_DEFAULT_THEME: CustomTheme = new OrbitBrandTheme();

export function orbitColorMetrics(color: ResourceColor): ColorMetrics | undefined {
  try {
    return ColorMetrics.resourceColor(color);
  } catch (err) {
    orbitLogWarn('OrbitTokens', 'Failed to convert ColorMetrics', err as Object);
    return undefined;
  }
}

export function orbitSegmentSelectedBg(palette: OrbitThemePalette): ColorMetrics | undefined {
  return orbitColorMetrics(palette.isDark ? '#F1F2F7' : '#14161D');
}

export function orbitSegmentSelectedFg(palette: OrbitThemePalette): ColorMetrics | undefined {
  return orbitColorMetrics(palette.isDark ? '#14161D' : '#FCFCFE');
}

export function orbitTintColorFilter(hexColor: string): drawing.ColorFilter | undefined {
  try {
    const clean = hexColor.startsWith('#') ? hexColor.substring(1) : hexColor;
    let alpha = 255;
    let red = 0;
    let green = 0;
    let blue = 0;
    if (clean.length === 8) {
      alpha = parseInt(clean.substring(0, 2), 16);
      red = parseInt(clean.substring(2, 4), 16);
      green = parseInt(clean.substring(4, 6), 16);
      blue = parseInt(clean.substring(6, 8), 16);
    } else if (clean.length === 6) {
      red = parseInt(clean.substring(0, 2), 16);
      green = parseInt(clean.substring(2, 4), 16);
      blue = parseInt(clean.substring(4, 6), 16);
    } else {
      return undefined;
    }
    const argb: common2D.Color = {
      alpha: isNaN(alpha) ? 255 : alpha,
      red: isNaN(red) ? 0 : red,
      green: isNaN(green) ? 0 : green,
      blue: isNaN(blue) ? 0 : blue,
    };
    return drawing.ColorFilter.createBlendModeColorFilter(argb, drawing.BlendMode.SRC_IN);
  } catch (err) {
    orbitLogWarn('OrbitTokens', 'Failed to create ColorFilter', err as Object);
    return undefined;
  }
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

  // Aliases kept locked to the exact same 4 fp values so no OS/device float drift occurs
  public static readonly FONT_TITLE_RES: number = OrbitTokens.FONT_TITLE;
  public static readonly FONT_SUBTITLE_RES: number = OrbitTokens.FONT_SHEET_TITLE;
  public static readonly FONT_BODY_RES: number = OrbitTokens.FONT_BODY;
  public static readonly FONT_SUBHEAD_RES: number = OrbitTokens.FONT_SUBHEAD;
  public static readonly FONT_META_RES: number = OrbitTokens.FONT_META;
  public static readonly FONT_CAPTION_RES: number = OrbitTokens.FONT_META;

  public static readonly MAX_FONT_SCALE_CHROME: number = 1.45;
  public static readonly MAX_FONT_SCALE_BODY: number = 2.0;

  public static readonly FAMILY_MONO: string = 'HarmonyOS Sans Mono';

  // Compact Popup / Menu / Popover Metrics (strictly on 4vp grid, proportional to 280vp sidebar)
  public static readonly MENU_WIDTH_COMPACT: number = 184;
  public static readonly MENU_WIDTH_STANDARD: number = 256;
  public static readonly MENU_ITEM_HEIGHT: number = 36;
  public static readonly MENU_ITEM_MIN_HEIGHT: number = 36;
  public static readonly MENU_HEADER_FIRST_HEIGHT: number = 20;
  public static readonly MENU_HEADER_HEIGHT: number = 24;
  public static readonly MENU_ICON_SIZE: number = 15;
  public static readonly MENU_END_ICON_SIZE: number = 13;

  // Orbital Quiet Precision 4vp Spatial Grid (2vp micro strictly for 2-line optical stacks & dense code rows)
  public static readonly SPACE_MICRO: number = 2;
  public static readonly SPACE_XS: number = 4;
  public static readonly SPACE_SM: number = 8;
  public static readonly SPACE_MD: number = 12;
  public static readonly SPACE_LG: number = 16;
  public static readonly SPACE_SECTION: number = 20;
  public static readonly SPACE_XL: number = 24;
  public static readonly SPACE_XXL: number = 32;

  // Canonical Motion & Gesture Durations (ms) aligned with .interface-design/system.md
  public static readonly DUR_FAST: number = 110;
  public static readonly DUR_UI: number = 150;
  public static readonly DUR_OVERLAY: number = 190;
  public static readonly DUR_PANEL: number = 240;
  public static readonly DUR_EXIT: number = 130;
  public static readonly LONG_PRESS_DURATION_MS: number = 300;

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
  // 4-tier neutral surface elevation
  recessed: ResourceColor;
  canvas: ResourceColor;
  drawer: ResourceColor;
  elevated: ResourceColor;
  listCard: ResourceColor;
  overlay: ResourceColor;
  code: ResourceColor;
  subtleSurface: ResourceColor;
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
  drawer: $r('app.color.orbit_surface_base'),
  elevated: $r('app.color.orbit_surface_raised'),
  listCard: $r('app.color.orbit_surface_raised'),
  overlay: $r('app.color.orbit_surface_overlay'),
  code: $r('app.color.orbit_code_bg'),
  subtleSurface: $r('app.color.orbit_surface_subtle'),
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
  tintPrimaryHex: '#FF14161D',
  tintMutedHex: '#FF6E7487',
  tintDirectHex: '#FF0F7B55',
  tintWarningHex: '#FFB45309',
  tintDangerHex: '#FFC8283B',
  statusBarContentHex: '#14161D'
};

const SHARED_NATIVE_COLORS_DARK: OrbitThemePalette = {
  id: 'dark',
  isDark: true,
  recessed: $r('app.color.orbit_surface_recessed'),
  canvas: $r('app.color.orbit_surface_base'),
  drawer: $r('app.color.orbit_surface_base'),
  elevated: $r('app.color.orbit_surface_raised'),
  listCard: $r('app.color.orbit_surface_raised'),
  overlay: $r('app.color.orbit_surface_overlay'),
  code: $r('app.color.orbit_code_bg'),
  subtleSurface: $r('app.color.orbit_surface_subtle'),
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
  tintPrimaryHex: '#FFF1F2F7',
  tintMutedHex: '#FF83889C',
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

// Centralized ArkUI V2 AttributeModifiers

export class OrbitTextModifier implements AttributeModifier<TextAttribute> {
  private readonly sizeFp: number;
  private readonly color: ResourceColor;
  private readonly weight: FontWeight;
  private readonly mono: boolean;
  private readonly maxScale: number;

  constructor(
    sizeFp: number,
    color: ResourceColor,
    weight: FontWeight,
    mono: boolean = false,
    maxScale: number = OrbitTokens.MAX_FONT_SCALE_BODY
  ) {
    this.sizeFp = sizeFp;
    this.color = color;
    this.weight = weight;
    this.mono = mono;
    this.maxScale = maxScale;
  }

  applyNormalAttribute(instance: TextAttribute): void {
    instance.fontSize(this.sizeFp);
    instance.fontWeight(this.weight);
    instance.fontColor(this.color);
    instance.maxFontScale(this.maxScale);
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
    instance.width(this.menuWidth);
    instance.radius(OrbitTokens.RADIUS_MD);
    instance.padding(OrbitTokens.SPACE_XS);
    instance.font({ size: OrbitTokens.FONT_SUBHEAD, weight: FontWeight.Normal });
    instance.fontColor(this.fgColor);
    instance.menuItemGroupDivider({
      strokeWidth: LengthMetrics.vp(OrbitTokens.HAIRLINE),
      color: this.dividerColor,
      startMargin: LengthMetrics.vp(OrbitTokens.SPACE_MD),
      endMargin: LengthMetrics.vp(OrbitTokens.SPACE_MD)
    });
  }
}

export class OrbitMenuHeaderItemModifier implements AttributeModifier<MenuItemAttribute> {
  private readonly isFirst: boolean;

  constructor(isFirst: boolean = true) {
    this.isFirst = isFirst;
  }

  applyNormalAttribute(instance: MenuItemAttribute): void {
    instance.constraintSize({ minHeight: 0 });
    instance.height(
      this.isFirst ? OrbitTokens.MENU_HEADER_FIRST_HEIGHT : OrbitTokens.MENU_HEADER_HEIGHT
    );
    instance.padding(0);
    instance.focusable(false);
    instance.hitTestBehavior(HitTestMode.None);
  }
}

export class OrbitMenuItemModifier implements AttributeModifier<MenuItemAttribute> {
  private readonly contentColor: ResourceColor;
  private readonly labelColor: ResourceColor;
  private readonly fixedCompactHeight: boolean;

  constructor(
    contentColor: ResourceColor,
    labelColor: ResourceColor,
    fixedCompactHeight: boolean = true
  ) {
    this.contentColor = contentColor;
    this.labelColor = labelColor;
    this.fixedCompactHeight = fixedCompactHeight;
  }

  applyNormalAttribute(instance: MenuItemAttribute): void {
    instance.contentFont({ size: OrbitTokens.FONT_SUBHEAD, weight: FontWeight.Normal });
    instance.contentFontColor(this.contentColor);
    instance.labelFont({ size: OrbitTokens.FONT_META, weight: FontWeight.Normal });
    instance.labelFontColor(this.labelColor);
    instance.constraintSize({ minHeight: OrbitTokens.MENU_ITEM_MIN_HEIGHT });
    if (this.fixedCompactHeight) {
      instance.height(OrbitTokens.MENU_ITEM_HEIGHT);
    }
  }
}

export function orbitCompactMenu(
  palette: OrbitThemePalette,
  menuWidth: number = OrbitTokens.MENU_WIDTH_COMPACT
): OrbitMenuModifier {
  return new OrbitMenuModifier(menuWidth, palette.fgPrimary, palette.hairline);
}

export function orbitMenuHeaderItem(isFirst: boolean = true): OrbitMenuHeaderItemModifier {
  return new OrbitMenuHeaderItemModifier(isFirst);
}

export function orbitMenuItem(
  palette: OrbitThemePalette,
  contentColor?: ResourceColor,
  fixedCompactHeight: boolean = true
): OrbitMenuItemModifier {
  return new OrbitMenuItemModifier(
    contentColor ?? palette.fgPrimary,
    palette.fgMuted,
    fixedCompactHeight
  );
}

export function orbitMenuSymbol(
  symbol: Resource,
  color: ResourceColor,
  size: number = OrbitTokens.MENU_ICON_SIZE
): SymbolGlyphModifier {
  return new SymbolGlyphModifier(symbol)
    .fontSize(size)
    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
    .fontColor([color]);
}

export class OrbitSurfaceModifier implements AttributeModifier<CommonAttribute> {
  private readonly bg: ResourceColor;
  private readonly borderCol: ResourceColor;
  private readonly borderWidth: number;
  private readonly shadowStyle?: ShadowStyle;

  constructor(
    bg: ResourceColor,
    borderCol: ResourceColor,
    borderWidth: number = OrbitTokens.HAIRLINE,
    shadowStyle?: ShadowStyle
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
  maxScale: number
): OrbitTextModifier {
  const colorKey = typeof color === 'string'
    ? color
    : `${(color as Resource).id ?? 0}_${(color as Resource).bundleName ?? ''}`;
  const key = `${tierKey}|${colorKey}|${weight}|${mono ? 1 : 0}|${maxScale}`;
  const existing = textModifierCache.get(key);
  if (existing !== undefined) {
    return existing;
  }
  const mod = new OrbitTextModifier(sizeFp, color, weight, mono, maxScale);
  textModifierCache.set(key, mod);
  return mod;
}

export function orbitTextTitle(
  color: ResourceColor,
  weight: FontWeight = FontWeight.Bold
): OrbitTextModifier {
  return cachedTextMod('title', OrbitTokens.FONT_TITLE, color, weight, false, OrbitTokens.MAX_FONT_SCALE_CHROME);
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
  return cachedTextMod('body', OrbitTokens.FONT_BODY, color, weight, false, OrbitTokens.MAX_FONT_SCALE_BODY);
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

export function orbitSpanHeadingFont(level: number): Font {
  const size = level <= 1 ? OrbitTokens.FONT_TITLE : OrbitTokens.FONT_BODY;
  return {
    size: size,
    weight: FontWeight.Bold
  };
}

export function orbitSpanBodyFont(
  weight: FontWeight = FontWeight.Normal,
  italic: boolean = false
): Font {
  return {
    size: OrbitTokens.FONT_BODY,
    weight: weight,
    style: italic ? FontStyle.Italic : FontStyle.Normal
  };
}

export function orbitSpanSubheadFont(
  weight: FontWeight = FontWeight.Normal,
  italic: boolean = false
): Font {
  return {
    size: OrbitTokens.FONT_SUBHEAD,
    weight: weight,
    style: italic ? FontStyle.Italic : FontStyle.Normal
  };
}

export function orbitSpanMetaFont(
  weight: FontWeight = FontWeight.Normal,
  italic: boolean = false
): Font {
  return {
    size: OrbitTokens.FONT_META,
    weight: weight,
    style: italic ? FontStyle.Italic : FontStyle.Normal
  };
}

export function orbitSpanMonoFont(
  weight: FontWeight = FontWeight.Normal,
  italic: boolean = false
): Font {
  return {
    size: OrbitTokens.FONT_META,
    weight: weight,
    family: OrbitTokens.FAMILY_MONO,
    style: italic ? FontStyle.Italic : FontStyle.Normal
  };
}

export function orbitButtonSubhead(
  fgColor: ResourceColor,
  bgColor: ResourceColor
): OrbitButtonModifier {
  return new OrbitButtonModifier(OrbitTokens.FONT_SUBHEAD, fgColor, bgColor);
}

export function orbitButtonMeta(
  fgColor: ResourceColor,
  bgColor: ResourceColor
): OrbitButtonModifier {
  return new OrbitButtonModifier(OrbitTokens.FONT_META, fgColor, bgColor);
}

export function orbitInputSubhead(
  fgColor: ResourceColor,
  placeholderColor: ResourceColor,
  bgColor: ResourceColor
): OrbitInputModifier {
  return new OrbitInputModifier(OrbitTokens.FONT_SUBHEAD, fgColor, placeholderColor, bgColor, false);
}

export function orbitInputMono(
  fgColor: ResourceColor,
  placeholderColor: ResourceColor,
  bgColor: ResourceColor
): OrbitInputModifier {
  return new OrbitInputModifier(OrbitTokens.FONT_META, fgColor, placeholderColor, bgColor, true);
}

export function orbitComposerArea(
  fgColor: ResourceColor,
  placeholderColor: ResourceColor
): OrbitComposerAreaModifier {
  return new OrbitComposerAreaModifier(fgColor, placeholderColor);
}

export const ORBIT_SHEET_NESTED_SCROLL: NestedScrollOptions = {
  scrollForward: NestedScrollMode.PARENT_FIRST,
  scrollBackward: NestedScrollMode.SELF_FIRST
};

export function orbitSurface(
  bg: ResourceColor,
  borderCol: ResourceColor = $r('app.color.orbit_border_subtle'),
  borderWidth: number = OrbitTokens.HAIRLINE,
  shadowStyle?: ShadowStyle
): OrbitSurfaceModifier {
  return new OrbitSurfaceModifier(bg, borderCol, borderWidth, shadowStyle);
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

export function resolveSemanticFileSymbol(basename: string): Resource {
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
    return $r('sys.symbol.gearshape');
  }
  if (lower === 'makefile' || lower === 'justfile') {
    return $r('sys.symbol.code_square');
  }
  if (lower === 'license' || lower.startsWith('readme') || lower.startsWith('changelog')) {
    return $r('sys.symbol.doc_text');
  }
  const dotIdx = lower.lastIndexOf('.');
  const ext = dotIdx >= 0 ? lower.substring(dotIdx + 1) : '';
  if (ext === 'toml' || ext === 'yaml' || ext === 'yml' || ext === 'ini' || ext === 'conf' || ext === 'json5') {
    return $r('sys.symbol.gearshape');
  }
  if (ext === 'sh' || ext === 'zsh' || ext === 'bash' || ext === 'fish' || ext === 'ps1') {
    return $r('sys.symbol.code_square');
  }
  if (ext === 'md' || ext === 'mdx' || ext === 'txt' || ext === 'rst' || ext === 'json' || ext === 'jsonc') {
    return $r('sys.symbol.doc_text');
  }
  if (
    ext === 'png' || ext === 'jpg' || ext === 'jpeg' || ext === 'webp' ||
    ext === 'gif' || ext === 'svg' || ext === 'ico' || ext === 'bmp' || ext === 'heic'
  ) {
    return $r('sys.symbol.picture');
  }
  if (ext === 'sql' || ext === 'sqlite' || ext === 'db') {
    return $r('sys.symbol.archivebox');
  }
  if (ORBIT_CODE_EXTS.includes(ext)) {
    return $r('sys.symbol.code');
  }
  return $r('sys.symbol.doc');
}
