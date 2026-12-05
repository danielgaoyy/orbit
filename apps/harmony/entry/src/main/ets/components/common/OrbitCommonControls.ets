import { UIUtils, uiMaterial } from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { HostCardDto } from '../../model/OrbitTypes';
import { orbitLogWarn } from '../../model/OrbitLogger';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  DARK_PALETTE,
  LIGHT_PALETTE,
  ORBIT_COLOR,
  OrbitTextModifier,
  OrbitThemePalette,
  OrbitTokens,
  orbitHeaderButtonMaterial,
  orbitTextMeta,
  orbitTextSheetTitle,
  orbitTextSubhead
} from '../../theme/OrbitTokens';

const SHEET_SUBTITLE_MONO_MODIFIER: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgMuted,
  FontWeight.Normal,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

const DEFAULT_COPY_HIT_REGION: Rectangle = {
  x: 0,
  y: 0,
  width: '100%',
  height: '100%'
};

export function dismissHarmonyKeyboard(uiContext: UIContext): void {
  try {
    uiContext.getFocusController().clearFocus();
  } catch (err) {
    orbitLogWarn('OrbitUI', 'Failed to clear focus', err as Object);
  }
}

export function isUserInitiatedScrollSource(source: ScrollSource): boolean {
  return source === ScrollSource.DRAG || source === ScrollSource.SCROLL_BAR;
}

export function resolveHostStatusColor(
  host: HostCardDto | null,
  _store?: OrbitHarmonyStore
): ResourceColor {
  if (host === null) {
    return ORBIT_COLOR.fgMuted;
  }
  if (host.connection_state === 'online_direct') {
    return ORBIT_COLOR.statusDirect;
  }
  if (host.connection_state === 'online_relay') {
    return ORBIT_COLOR.statusRelay;
  }
  if (
    host.connection_state === 'connecting_direct' ||
    host.connection_state === 'connecting_relay'
  ) {
    return ORBIT_COLOR.statusWarning;
  }
  return ORBIT_COLOR.statusDanger;
}

export function resolveSelectedHost(store: OrbitHarmonyStore): HostCardDto | null {
  if (store.currentHostDetail !== null) {
    return store.currentHostDetail.host;
  }
  for (let i = 0; i < store.hosts.length; i++) {
    if (store.hosts[i].host_id === store.selectedHostId) {
      return store.hosts[i];
    }
  }
  return null;
}

@ComponentV2
export struct OrbitSectionHeader {
  @Param @Require title: ResourceStr;
  @Param isFirst: boolean = false;
  @BuilderParam trailing?: () => void;

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Text(this.title)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      if (this.trailing !== undefined) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          this.trailing()
        }
        .flexShrink(0)
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_XS,
      right: OrbitTokens.SPACE_XS,
      top: this.isFirst ? OrbitTokens.SPACE_SM : OrbitTokens.SPACE_SECTION,
      bottom: OrbitTokens.SPACE_SM
    })
    .alignItems(VerticalAlign.Center)
  }
}

@ComponentV2
export struct OrbitIcon {
  @Param @Require icon: Resource;
  @Param iconSize: number = 16;
  @Param iconColor: ResourceColor = ORBIT_COLOR.iconPrimary;
  @Param iconOpacity: number = 1;

  build() {
    Image(this.icon)
      .width(this.iconSize)
      .height(this.iconSize)
      .objectFit(ImageFit.Contain)
      .fillColor(this.iconColor)
      .opacity(this.iconOpacity)
      .draggable(false)
      .flexShrink(0)
  }
}

/**
 * Shared native HarmonyOS 7+ (API 26) circular header control primitive:
 * - `40×40vp` circle (`OrbitTokens.HIT_COMPACT`) backed by `uiMaterial.ImmersiveMaterial`
 *   with interactive touch deformation (`interactive: true`) and automatic graceful fallback
 *   to `palette.subtleSurface` when immersive material is unsupported.
 * - Native `SymbolGlyph($r('sys.symbol.*'))` with optional `ReplaceSymbolEffect` transitions.
 * - Optional ringed shoulder status dot (`6vp` core + `1.5vp` cutout border) that never bleeds
 *   into icon strokes across light and dark surfaces.
 */
@ComponentV2
export struct OrbitHeaderIconButton {
  @Param @Require symbol: Resource;
  @Param iconSize: number = OrbitTokens.HEADER_SYMBOL_SIZE;
  @Param iconWeight: FontWeight = FontWeight.Normal;
  @Param iconColor: ResourceColor = ORBIT_COLOR.iconPrimary;
  @Param @Require accessibilityLabel: Resource;
  @Param buttonSize: number = OrbitTokens.HIT_COMPACT;
  @Param badgeColor: ResourceColor | null = null;
  @Param useImmersiveMaterial: boolean = true;
  @Param showFallbackBorder: boolean = true;
  @Param isEnabled: boolean = true;
  @Param symbolTrigger: number = 0;
  @Param isActive: boolean = false;
  @Param triggerHaptic: boolean = true;
  @Event onAction: () => void = () => {};

  @Local private isPressed: boolean = false;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  private resolvedMaterial(): uiMaterial.Material | undefined {
    if (!this.useImmersiveMaterial) {
      return undefined;
    }
    return orbitHeaderButtonMaterial();
  }

  private isMaterialActive(): boolean {
    return this.resolvedMaterial() !== undefined;
  }

  private resolvedFallbackBg(): ResourceColor {
    if (this.isMaterialActive()) {
      return Color.Transparent;
    }
    if (this.isActive) {
      return ORBIT_COLOR.accentPrimarySoft;
    }
    return ORBIT_COLOR.subtleSurface;
  }

  private resolvedScale(): number {
    if (this.shellStore.reducedMotion || this.isMaterialActive()) {
      return 1;
    }
    return this.isPressed ? 0.95 : 1;
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      if (this.isMaterialActive()) {
        // Pure `systemMaterial` node: intentionally omits `backgroundColor`/`border`/`shadow`
        // per ArkUI API 26 contract so the native HarmonyOS 7 glass fill, specular rim, soft
        // shadow, and interactive press deformation render unmodified.
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL, stateEffect: true }) {
          SymbolGlyph(this.symbol)
            .fontSize(this.iconSize)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(this.iconWeight)
            .fontColor([this.iconColor])
            .opacity(this.isEnabled ? 1 : 0.45)
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .symbolEffect(
              new ReplaceSymbolEffect(EffectScope.WHOLE),
              this.shellStore.reducedMotion ? 0 : this.symbolTrigger
            )
        }
        .width(this.buttonSize)
        .height(this.buttonSize)
        .padding(0)
        .enabled(this.isEnabled)
        .systemMaterial(this.resolvedMaterial())
        .hoverEffect(this.isEnabled ? HoverEffect.Highlight : HoverEffect.None)
        .accessibilityText(this.accessibilityLabel)
        .onClick((): void => {
          if (!this.isEnabled) {
            return;
          }
          if (this.triggerHaptic) {
            this.store.triggerHapticPreset('selection');
          }
          this.onAction();
        })
      } else {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph(this.symbol)
            .fontSize(this.iconSize)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(this.iconWeight)
            .fontColor([this.iconColor])
            .opacity(this.isEnabled ? 1 : 0.45)
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .symbolEffect(
              new ReplaceSymbolEffect(EffectScope.WHOLE),
              this.shellStore.reducedMotion ? 0 : this.symbolTrigger
            )
        }
        .width(this.buttonSize)
        .height(this.buttonSize)
        .padding(0)
        .enabled(this.isEnabled)
        .backgroundColor(this.resolvedFallbackBg())
        .border(
          this.isActive
            ? { width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.borderDefault }
            : (this.showFallbackBorder
              ? { width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline }
              : { width: 0, color: Color.Transparent })
        )
        .hoverEffect(this.isEnabled ? HoverEffect.Highlight : HoverEffect.None)
        .scale({ x: this.resolvedScale(), y: this.resolvedScale() })
        .animation(
          OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.shellStore.reducedMotion)
        )
        .accessibilityText(this.accessibilityLabel)
        .onTouch((ev: TouchEvent): void => {
          if (!this.isEnabled) {
            this.isPressed = false;
            return;
          }
          if (ev.type === TouchType.Down) {
            this.isPressed = true;
          } else if (ev.type === TouchType.Up || ev.type === TouchType.Cancel) {
            this.isPressed = false;
          }
        })
        .onClick((): void => {
          if (!this.isEnabled) {
            return;
          }
          if (this.triggerHaptic) {
            this.store.triggerHapticPreset('selection');
          }
          this.onAction();
        })
      }

      if (this.badgeColor !== null) {
        Row()
          .width(OrbitTokens.DOT_SIZE + 3)
          .height(OrbitTokens.DOT_SIZE + 3)
          .borderRadius((OrbitTokens.DOT_SIZE + 3) / 2)
          .backgroundColor(this.badgeColor)
          .border({
            width: 1.5,
            color: ORBIT_COLOR.canvas
          })
          .margin({ top: 1, right: 1 })
          .hitTestBehavior(HitTestMode.None)
      }
    }
    .width(this.buttonSize)
    .height(this.buttonSize)
    .flexShrink(0)
  }
}

export type OrbitSpinnerTone = 'muted' | 'secondary' | 'primary' | 'onAccent' | 'warning';

interface OrbitSpinnerVisuals {
  gradient: LinearGradient;
  trackColor: string;
}

const SPINNER_VISUALS_LIGHT: Map<OrbitSpinnerTone, OrbitSpinnerVisuals> =
  new Map<OrbitSpinnerTone, OrbitSpinnerVisuals>();
const SPINNER_VISUALS_DARK: Map<OrbitSpinnerTone, OrbitSpinnerVisuals> =
  new Map<OrbitSpinnerTone, OrbitSpinnerVisuals>();

function resolveSpinnerBaseHexRgb(tone: OrbitSpinnerTone, isDark: boolean): string {
  const palette: OrbitThemePalette = isDark ? DARK_PALETTE : LIGHT_PALETTE;
  if (tone === 'muted') {
    return palette.tintMutedHex.slice(3);
  }
  if (tone === 'primary') {
    return palette.tintPrimaryHex.slice(3);
  }
  if (tone === 'warning') {
    return palette.tintWarningHex.slice(3);
  }
  if (tone === 'onAccent') {
    return isDark ? '14161D' : 'FCFCFE';
  }
  return isDark ? 'B2B6C7' : '4A5060';
}

function resolveSpinnerVisuals(tone: OrbitSpinnerTone, isDark: boolean): OrbitSpinnerVisuals {
  const cache: Map<OrbitSpinnerTone, OrbitSpinnerVisuals> =
    isDark ? SPINNER_VISUALS_DARK : SPINNER_VISUALS_LIGHT;
  const cached: OrbitSpinnerVisuals | undefined = cache.get(tone);
  if (cached !== undefined) {
    return cached;
  }
  const rgb: string = resolveSpinnerBaseHexRgb(tone, isDark);
  const visuals: OrbitSpinnerVisuals = {
    gradient: new LinearGradient([
      { color: `#0D${rgb}`, offset: 0 },
      { color: `#8C${rgb}`, offset: 0.55 },
      { color: `#FF${rgb}`, offset: 1 }
    ]),
    trackColor: `#24${rgb}`
  };
  cache.set(tone, visuals);
  return visuals;
}

function flushUiUpdatesSafely(): void {
  try {
    UIUtils.flushUIUpdates();
  } catch (_err) {
    // Fallback when invoked outside a normal flush context (e.g., mid-layout recycle).
  }
}

function applySyncSafely(mutate: () => void): void {
  try {
    UIUtils.applySync(mutate);
  } catch (_err) {
    mutate();
  }
}

/**
 * Desktop-parity orbital comet spinner (`apps/desktop/src/components/ui/orbit-spinner.tsx`):
 * - Whisper-light 14% full orbital track + 90° tapered gradient comet arc (`5% -> 55% -> 100%`).
 * - Pure RenderService GPU `rotate` animation (`850ms` linear infinite, zero JS frame callbacks).
 * - Under `reducedMotion`, replaces rotation with a calm opacity pulse (`2.4s` full cycle).
 */
@ComponentV2
export struct OrbitSpinner {
  @Param spinnerSize: number = 14;
  @Param strokeWidth: number = 0;
  @Param tone: OrbitSpinnerTone = 'secondary';
  @Param ringOpacity: number = 1;
  @Param accessibilityLabel: Resource | undefined = undefined;

  @Local private spinAngle: number = 0;
  @Local private pulseOpacity: number = 1;
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private isAttached: boolean = false;

  private resolvedStrokeWidth(): number {
    if (this.strokeWidth > 0) {
      return this.strokeWidth;
    }
    if (this.spinnerSize >= 24) {
      return 2.0;
    }
    return Math.max(1.4, Math.round(this.spinnerSize * 0.115 * 10) / 10);
  }

  private stopMotion(): void {
    try {
      const uiCtx: UIContext = this.getUIContext();
      flushUiUpdatesSafely();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applySyncSafely((): void => {
          this.spinAngle = 0;
          this.pulseOpacity = 1;
        });
      });
    } catch (_err) {
      this.spinAngle = 0;
      this.pulseOpacity = 1;
    }
  }

  private startMotion(): void {
    this.stopMotion();
    if (!this.isAttached) {
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      flushUiUpdatesSafely();
      if (this.shellStore.reducedMotion) {
        uiCtx.animateTo(
          {
            duration: 1200,
            curve: Curve.EaseInOut,
            iterations: -1,
            playMode: PlayMode.Alternate
          },
          (): void => {
            applySyncSafely((): void => {
              this.pulseOpacity = 0.42;
            });
          }
        );
      } else {
        uiCtx.animateTo(
          {
            duration: 850,
            curve: Curve.Linear,
            iterations: -1,
            playMode: PlayMode.Normal
          },
          (): void => {
            applySyncSafely((): void => {
              this.spinAngle = 360;
            });
          }
        );
      }
    } catch (err) {
      orbitLogWarn('OrbitSpinner', 'Failed to start spinner animation', err as Object);
    }
  }

  @Monitor('shellStore.reducedMotion')
  onReducedMotionChanged(_mon: IMonitor): void {
    if (!this.isAttached) {
      return;
    }
    this.startMotion();
  }

  aboutToReuse(): void {
    this.isAttached = true;
    this.startMotion();
  }

  aboutToRecycle(): void {
    this.isAttached = false;
    this.stopMotion();
  }

  aboutToDisappear(): void {
    this.isAttached = false;
    this.stopMotion();
  }

  build() {
    if (this.accessibilityLabel !== undefined) {
      Stack({ alignContent: Alignment.Center }) {
        Progress({ value: 27, total: 100, type: ProgressType.Ring })
          .width(this.spinnerSize)
          .height(this.spinnerSize)
          .color(resolveSpinnerVisuals(this.tone, this.store.palette.isDark).gradient)
          .backgroundColor(resolveSpinnerVisuals(this.tone, this.store.palette.isDark).trackColor)
          .style({
            strokeWidth: this.resolvedStrokeWidth(),
            shadow: false,
            enableSmoothEffect: false
          })
          .opacity(this.ringOpacity * this.pulseOpacity)
          .rotate({ angle: this.spinAngle })
          .onAppear((): void => {
            this.isAttached = true;
            this.startMotion();
          })
          .onDisAppear((): void => {
            this.isAttached = false;
            this.stopMotion();
          })
          .accessibilityLevel('no')
          .hitTestBehavior(HitTestMode.None)
          .flexShrink(0)
      }
      .width(this.spinnerSize)
      .height(this.spinnerSize)
      .accessibilityGroup(true)
      .accessibilityLevel('yes')
      .accessibilityText(this.accessibilityLabel as Resource)
      .hitTestBehavior(HitTestMode.None)
      .flexShrink(0)
    } else {
      Progress({ value: 27, total: 100, type: ProgressType.Ring })
        .width(this.spinnerSize)
        .height(this.spinnerSize)
        .color(resolveSpinnerVisuals(this.tone, this.store.palette.isDark).gradient)
        .backgroundColor(resolveSpinnerVisuals(this.tone, this.store.palette.isDark).trackColor)
        .style({
          strokeWidth: this.resolvedStrokeWidth(),
          shadow: false,
          enableSmoothEffect: false
        })
        .opacity(this.ringOpacity * this.pulseOpacity)
        .rotate({ angle: this.spinAngle })
        .onAppear((): void => {
          this.isAttached = true;
          this.startMotion();
        })
        .onDisAppear((): void => {
          this.isAttached = false;
          this.stopMotion();
        })
        .accessibilityLevel('no')
        .hitTestBehavior(HitTestMode.None)
        .flexShrink(0)
    }
  }
}

@ComponentV2
export struct OrbitHostStatusDot {
  @Param host: HostCardDto | null = null;
  @Param dotSize: number = OrbitTokens.DOT_SIZE;

  private isConnecting(): boolean {
    if (this.host === null) {
      return false;
    }
    return (
      this.host.connection_state === 'connecting_direct' ||
      this.host.connection_state === 'connecting_relay'
    );
  }

  build() {
    if (this.isConnecting()) {
      OrbitSpinner({
        spinnerSize: Math.max(11, this.dotSize + 4),
        tone: 'warning'
      })
    } else {
      Row()
        .width(this.dotSize)
        .height(this.dotSize)
        .borderRadius(this.dotSize / 2)
        .backgroundColor(resolveHostStatusColor(this.host))
        .flexShrink(0)
    }
  }
}

export interface OrbitMenuActionParams {
  icon?: Resource;
  symbol?: Resource;
  symbolWeight?: FontWeight;
  iconColor: ResourceColor;
  label: ResourceStr;
  labelColor?: ResourceColor;
  labelInfo?: ResourceStr;
  selected?: boolean;
  iconSize?: number;
  minRowHeight?: number;
}

@ComponentV2
export struct OrbitMenuActionRow {
  @Param icon: Resource | undefined = undefined;
  @Param symbol: Resource | undefined = undefined;
  @Param symbolWeight: FontWeight = FontWeight.Normal;
  @Param @Require iconColor: ResourceColor;
  @Param @Require label: ResourceStr;
  @Param labelColor: ResourceColor | undefined = undefined;
  @Param labelInfo: ResourceStr | undefined = undefined;
  @Param selected: boolean = false;
  @Param iconSize: number = OrbitTokens.MENU_ICON_SIZE;
  @Param minRowHeight: number = OrbitTokens.MENU_ITEM_MIN_HEIGHT;

  build() {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.symbol !== undefined) {
          SymbolGlyph(this.symbol)
            .fontSize(this.iconSize)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(this.symbolWeight)
            .fontColor([this.iconColor])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        } else if (this.icon !== undefined) {
          OrbitIcon({
            icon: this.icon,
            iconSize: this.iconSize,
            iconColor: this.iconColor
          })
        }
      }
      .width(OrbitTokens.MENU_ICON_SLOT_SIZE)
      .height(OrbitTokens.MENU_ICON_SLOT_SIZE)
      .flexShrink(0)

      Column({ space: OrbitTokens.SPACE_MICRO }) {
        Text(this.label)
          .attributeModifier(
            orbitTextSubhead(
              this.labelColor ?? ORBIT_COLOR.fgPrimary,
              this.selected ? FontWeight.Medium : FontWeight.Normal
            )
          )
          .maxLines(this.labelInfo !== undefined ? 1 : 2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        if (this.labelInfo !== undefined) {
          Text(this.labelInfo)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.selected) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(OrbitTokens.MENU_END_ICON_SIZE + 2)
          .minFontScale(1)
          .maxFontScale(1)
          .fontWeight(FontWeight.Medium)
          .fontColor([ORBIT_COLOR.accentPrimary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: this.minRowHeight })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: this.labelInfo !== undefined ? OrbitTokens.MENU_ITEM_TWO_LINE_PAD_Y : OrbitTokens.SPACE_XS,
      bottom: this.labelInfo !== undefined ? OrbitTokens.MENU_ITEM_TWO_LINE_PAD_Y : OrbitTokens.SPACE_XS
    })
    .alignItems(VerticalAlign.Center)
  }
}

@ComponentV2
export struct OrbitDisclosureChevron {
  @Param expanded: boolean = false;
  @Param iconSize: number = 12;
  @Param slotSize: number = 16;
  @Param @Require iconColor: ResourceColor;

  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  build() {
    Stack({ alignContent: Alignment.Center }) {
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(this.iconSize)
        .minFontScale(1)
        .maxFontScale(1)
        .fontWeight(FontWeight.Medium)
        .fontColor([this.iconColor])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .rotate({ angle: this.expanded ? 90 : 0 })
        .animation(
          OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
        )
    }
    .width(this.slotSize)
    .height(this.slotSize)
    .flexShrink(0)
  }
}

/**
 * Non-interactive section label rendered exclusively inside native `MenuItemGroup({ header })`.
 * Horizontal `12vp` inset is supplied automatically by ArkUI's `MenuItemGroup` header container,
 * so this view omits left/right padding to stay flush with `OrbitMenuActionRow` leading icons.
 */
@ComponentV2
export struct OrbitMenuSectionHeader {
  @Param @Require title: ResourceStr;
  @Param isFirst: boolean = true;

  build() {
    Row() {
      Text(this.title)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
        .lineHeight(OrbitTokens.LINE_HEIGHT_HEADER_SUBTITLE)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding({
      left: 0,
      right: 0,
      top: this.isFirst ? OrbitTokens.MENU_HEADER_TOP_FIRST_VP : OrbitTokens.MENU_HEADER_TOP_VP,
      bottom: OrbitTokens.MENU_HEADER_BOTTOM_VP
    })
    .alignItems(VerticalAlign.Center)
    .focusable(false)
    .hitTestBehavior(HitTestMode.None)
  }
}

@ComponentV2
export struct OrbitSheetHeader {
  @Param @Require title: ResourceStr;
  @Param subtitle: ResourceStr = '';
  @Param subtitleMono: boolean = false;
  @Param showClose: boolean = true;
  @BuilderParam trailingActions?: () => void;
  @Event onClose: () => void = () => {};

  private get hasSubtitle(): boolean {
    return typeof this.subtitle === 'string' ? this.subtitle.length > 0 : true;
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          Text(this.title)
            .attributeModifier(orbitTextSheetTitle(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.hasSubtitle) {
            Text(this.subtitle)
              .attributeModifier(
                this.subtitleMono
                  ? SHEET_SUBTITLE_MONO_MODIFIER
                  : orbitTextMeta(ORBIT_COLOR.fgMuted)
              )
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.trailingActions !== undefined) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            this.trailingActions()
          }
          .flexShrink(0)
          .alignItems(VerticalAlign.Center)
        }

        if (this.showClose) {
          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.xmark'),
            iconSize: 18,
            iconColor: ORBIT_COLOR.iconPrimary,
            accessibilityLabel: $r('app.string.common_close'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            showFallbackBorder: false,
            onAction: (): void => {
              this.onClose();
            }
          })
        }
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_MD,
        bottom: OrbitTokens.SPACE_MD
      })
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .width('100%')
    }
    .width('100%')
  }
}

@ComponentV2
export struct OrbitCopyIconButton {
  @Param @Require content: string;
  @Param toastLabel: ResourceStr | undefined = undefined;
  @Param accessibilityLabel: Resource = $r('app.string.action_copy');
  @Param buttonSize: number = OrbitTokens.HIT_COMPACT;
  @Param iconSize: number = 15;
  @Param iconColor: ResourceColor | undefined = undefined;
  @Param minHitSize: number = OrbitTokens.HIT_COMPACT;
  @Param hitRegion: Rectangle | undefined = undefined;

  @Local copied: boolean = false;
  private timerId: number = -1;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private clearCopiedTimer(): void {
    if (this.timerId !== -1) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
  }

  private resolvedResponseRegion(): Rectangle {
    if (this.hitRegion !== undefined) {
      return this.hitRegion;
    }
    if (this.buttonSize < this.minHitSize) {
      const pad: number = (this.minHitSize - this.buttonSize) / 2;
      return {
        x: -pad,
        y: -pad,
        width: this.minHitSize,
        height: this.minHitSize
      };
    }
    return DEFAULT_COPY_HIT_REGION;
  }

  aboutToRecycle(): void {
    this.clearCopiedTimer();
    this.copied = false;
  }

  aboutToDisappear(): void {
    this.clearCopiedTimer();
  }

  build() {
    Button({ type: ButtonType.Circle, stateEffect: true }) {
      SymbolGlyph(
        this.copied
          ? $r('sys.symbol.checkmark')
          : $r('sys.symbol.rectangle_portrait_on_rectangle_portrait')
      )
        .fontSize(this.iconSize)
        .minFontScale(1)
        .maxFontScale(1)
        .fontWeight(this.copied ? FontWeight.Medium : FontWeight.Normal)
        .fontColor([
          this.copied
            ? ORBIT_COLOR.statusDirect
            : (this.iconColor ?? ORBIT_COLOR.iconSecondary)
        ])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
    }
    .width(this.buttonSize)
    .height(this.buttonSize)
    .responseRegion(this.resolvedResponseRegion())
    .padding(0)
    .backgroundColor(Color.Transparent)
    .enabled(this.content.length > 0)
    .opacity(this.content.length > 0 ? 1 : 0.4)
    .hoverEffect(this.content.length > 0 ? HoverEffect.Highlight : HoverEffect.None)
    .accessibilityText(this.accessibilityLabel)
    .onClick((): void => {
      if (this.content.length === 0) {
        return;
      }
      this.store.copyToClipboard(this.content, this.toastLabel);
      this.copied = true;
      this.clearCopiedTimer();
      this.timerId = setTimeout((): void => {
        this.copied = false;
        this.timerId = -1;
      }, 1600);
    })
  }
}
