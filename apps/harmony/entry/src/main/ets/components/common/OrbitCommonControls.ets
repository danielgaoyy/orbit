import { FrameCallback, uiMaterial } from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { HostCardDto } from '../../model/OrbitTypes';
import { orbitLogWarn } from '../../model/OrbitLogger';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { ORBIT_SYMBOL_FONT_FAMILY, OrbitSymbolSource } from '../../theme/OrbitSymbolFont';
import {
  applySyncUiUpdateSafely,
  resolveButtonA11yHintModifier
} from './OrbitSharedModifiers';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  shouldSuppressDrawerSwipeClick
} from '../shell/DrawerGestureLogic';
import {
  DARK_PALETTE,
  LIGHT_PALETTE,
  ORBIT_COLOR,
  OrbitTextModifier,
  OrbitThemePalette,
  OrbitTokens,
  orbitHeaderButtonMaterial,
  orbitInteractiveRowBg,
  orbitTextMeta,
  orbitTextSheetTitle,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';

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

let lastKeyboardDismissAtMs: number = 0;

export function dismissHarmonyKeyboard(uiContext: UIContext): void {
  const now = Date.now();
  if (now - lastKeyboardDismissAtMs < 180) {
    return;
  }
  lastKeyboardDismissAtMs = now;
  try {
    uiContext.getFocusController().clearFocus();
  } catch (err) {
    orbitLogWarn('OrbitUI', 'Failed to clear focus', err as Object);
  }
}

export function isUserInitiatedScrollSource(source: ScrollSource): boolean {
  return (
    source === ScrollSource.DRAG ||
    source === ScrollSource.SCROLL_BAR ||
    source === ScrollSource.OTHER_USER_INPUT
  );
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
  @Param @Require icon: OrbitSymbolSource;
  @Param iconSize: number = 16;
  @Param iconColor: ResourceColor = ORBIT_COLOR.iconPrimary;
  @Param iconWeight: FontWeight = FontWeight.Normal;
  @Param iconOpacity: number = 1;

  build() {
    if (typeof this.icon === 'string') {
      Text(this.icon)
        .fontFamily(ORBIT_SYMBOL_FONT_FAMILY)
        .fontSize(this.iconSize)
        .lineHeight(this.iconSize)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor(this.iconColor)
        .opacity(this.iconOpacity)
        .textAlign(TextAlign.Center)
        .width(this.iconSize)
        .height(this.iconSize)
        .flexShrink(0)
    } else {
      SymbolGlyph(this.icon)
        .fontSize(this.iconSize)
        .minFontScale(1)
        .maxFontScale(1)
        .fontWeight(this.iconWeight)
        .fontColor([this.iconColor])
        .opacity(this.iconOpacity)
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .flexShrink(0)
    }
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
const HEADER_40_TO_48_HIT_REGION: Rectangle = {
  x: -4,
  y: -4,
  width: OrbitTokens.HIT_MIN,
  height: OrbitTokens.HIT_MIN
};
const REPLACE_WHOLE_SYMBOL_EFFECT: ReplaceSymbolEffect = new ReplaceSymbolEffect(EffectScope.WHOLE);

@ComponentV2
export struct OrbitHeaderIconButton {
  @Param @Require symbol: Resource;
  @Param iconSize: number = OrbitTokens.HEADER_SYMBOL_SIZE;
  @Param iconWeight: FontWeight = FontWeight.Normal;
  @Param iconColor: ResourceColor = ORBIT_COLOR.iconPrimary;
  @Param @Require accessibilityLabel: Resource;
  @Param accessibilityHint: Resource | undefined = undefined;
  @Param buttonSize: number = OrbitTokens.HIT_COMPACT;
  @Param badgeColor: ResourceColor | null = null;
  @Param useImmersiveMaterial: boolean = true;
  @Param showFallbackBorder: boolean = true;
  @Param fallbackBgColor: ResourceColor | undefined = undefined;
  @Param isEnabled: boolean = true;
  @Param symbolTrigger: number = 0;
  @Param isActive: boolean = false;
  @Param triggerHaptic: boolean = true;
  @Event onAction: () => void = () => {};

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
    if (this.fallbackBgColor !== undefined) {
      return this.fallbackBgColor;
    }
    if (this.isActive) {
      return ORBIT_COLOR.accentPrimarySoft;
    }
    return ORBIT_COLOR.subtleSurface;
  }

  private resolvedResponseRegion(): Rectangle {
    if (this.buttonSize === OrbitTokens.HIT_COMPACT) {
      return HEADER_40_TO_48_HIT_REGION;
    }
    const targetSize: number = Math.max(OrbitTokens.HIT_MIN, this.buttonSize);
    const offset: number = -Math.max(0, (OrbitTokens.HIT_MIN - this.buttonSize) / 2);
    return {
      x: offset,
      y: offset,
      width: targetSize,
      height: targetSize
    };
  }

  private resolvedMaterialIconWeight(): FontWeight {
    if (!this.isActive) {
      return this.iconWeight;
    }
    if (
      this.iconWeight === FontWeight.Bold ||
      this.iconWeight === FontWeight.Bolder ||
      this.iconWeight === FontWeight.Medium
    ) {
      return this.iconWeight;
    }
    return FontWeight.Medium;
  }

  private resolvedMaterialIconColor(): ResourceColor {
    return this.isActive ? ORBIT_COLOR.accentPrimary : this.iconColor;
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
            .fontWeight(this.resolvedMaterialIconWeight())
            .fontColor([this.resolvedMaterialIconColor()])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .symbolEffect(
              REPLACE_WHOLE_SYMBOL_EFFECT,
              this.shellStore.reducedMotion ? 0 : this.symbolTrigger
            )
        }
        .width(this.buttonSize)
        .height(this.buttonSize)
        .padding(0)
        .enabled(this.isEnabled)
        .systemMaterial(this.resolvedMaterial())
        .hoverEffect(this.isEnabled ? HoverEffect.Highlight : HoverEffect.None)
        .responseRegion(this.resolvedResponseRegion())
        .accessibilityText(this.accessibilityLabel)
        .accessibilitySelected(this.isActive)
        .attributeModifier(resolveButtonA11yHintModifier(this.accessibilityHint))
        .onClick((): void => {
          if (!this.isEnabled || shouldSuppressDrawerSwipeClick()) {
            return;
          }
          if (this.triggerHaptic) {
            this.store.triggerHapticPreset('selection');
          }
          this.onAction();
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      } else {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph(this.symbol)
            .fontSize(this.iconSize)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(this.resolvedMaterialIconWeight())
            .fontColor([this.resolvedMaterialIconColor()])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .symbolEffect(
              REPLACE_WHOLE_SYMBOL_EFFECT,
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
        .responseRegion(this.resolvedResponseRegion())
        .accessibilityText(this.accessibilityLabel)
        .accessibilitySelected(this.isActive)
        .attributeModifier(resolveButtonA11yHintModifier(this.accessibilityHint))
        .clickEffect(
          this.isEnabled && !this.shellStore.reducedMotion
            ? { level: ClickEffectLevel.LIGHT, scale: 0.94 }
            : null
        )
        .onClick((): void => {
          if (!this.isEnabled || shouldSuppressDrawerSwipeClick()) {
            return;
          }
          if (this.triggerHaptic) {
            this.store.triggerHapticPreset('selection');
          }
          this.onAction();
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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
          .accessibilityLevel('no')
      }
    }
    .width(this.buttonSize)
    .height(this.buttonSize)
    .clip(false)
    .responseRegion(this.resolvedResponseRegion())
    .opacity(this.isEnabled ? 1 : 0.45)
    .flexShrink(0)
  }
}

class BottomScrollSettlerFrameCallback extends FrameCallback {
  private readonly fn: () => void;

  constructor(fn: () => void) {
    super();
    this.fn = fn;
  }

  onFrame(_frameTimeInNanos: number): void {
    this.fn();
  }
}

export interface OrbitBottomScrollHost {
  getUIContext: () => UIContext | null;
  getScroller: () => Scroller;
  getTargetIndex: () => number;
  isStillValid: () => boolean;
  onSettled: (atBottom: boolean) => void;
  onCancelled?: () => void;
}

const EXPLICIT_JUMP_CHECK_DELAYS_MS: number[] = [40, 110, 220, 380];
const AUTO_FOLLOW_CHECK_DELAYS_MS: number[] = [80];
const EXTRA_GRACE_DELAY_MS: number = 160;
const MAX_EXPLICIT_GRACE_PASSES: number = 2;
const MAX_AUTO_GRACE_PASSES: number = 1;

export function isScrollerTrulyAtBottom(scroller: Scroller, targetIdx: number): boolean {
  let atEnd = false;
  try {
    atEnd = scroller.isAtEnd();
  } catch (_err) {
    return false;
  }
  if (!atEnd) {
    return false;
  }
  if (targetIdx >= 0) {
    try {
      const rect = scroller.getItemRect(targetIdx);
      // If ArkUI has not laid out the trailing ListItem inside the viewport yet, treat as unsettled.
      if (rect !== undefined && Number.isFinite(rect.height) && rect.height <= 0) {
        return false;
      }
    } catch (_err) {
      // Transient scroller/layout error means the trailing ListItem rect is not confirmed visible.
      return false;
    }
  }
  return true;
}

export function isListScrollerTrulyAtTop(
  scroller: Scroller,
  firstVisibleIndex: number,
  startPaddingVp: number = 0
): boolean {
  if (firstVisibleIndex > 0) {
    return false;
  }
  try {
    const rect = scroller.getItemRect(0);
    if (rect !== undefined && Number.isFinite(rect.y)) {
      return rect.y >= startPaddingVp - 1.5;
    }
  } catch (_err) {
    // Fall back to currentOffset when item 0 is not laid out yet.
  }
  const y = readScrollerOffsetY(scroller);
  return !Number.isFinite(y) || y <= 1.5;
}

function readScrollerOffsetY(scroller: Scroller): number {
  try {
    const offset = scroller.currentOffset();
    if (offset !== undefined && Number.isFinite(offset.yOffset)) {
      return offset.yOffset;
    }
  } catch (_err) {
    // Ignore transient detached scroller state.
  }
  return Number.NaN;
}

/**
 * Multi-pass bottom-scroll settler for ArkUI `List` + `LazyForEach` + `maintainVisibleContentPosition`.
 *
 * When jumping across recycled variable-height rows (Markdown tables, code blocks, `StyledString`
 * applied inside `Text.onAppear`, diagrams), item heights expand over 1–4 frames after the initial
 * `scrollToIndex`, pushing the true bottom off-screen. This controller re-snaps until two
 * consecutive checks confirm `isAtEnd()` with a stable offset (or exits immediately when cancelled
 * by an active user upward drag, session switch, or component unmount).
 */
export class OrbitBottomScrollSettler {
  private readonly host: OrbitBottomScrollHost;
  private gen: number = 0;
  private active: boolean = false;
  private timerId: number = -1;
  private lastOffsetY: number = Number.NaN;
  private stableAtEndPasses: number = 0;
  private gracePassesRemaining: number = 0;
  private requiredStablePasses: number = 2;

  constructor(host: OrbitBottomScrollHost) {
    this.host = host;
  }

  public isActive(): boolean {
    return this.active;
  }

  public cancel(): void {
    this.gen += 1;
    this.active = false;
    this.clearTimer();
  }

  private clearTimer(): void {
    if (this.timerId !== -1) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
  }

  private snapToTarget(scroller: Scroller, targetIdx: number): void {
    if (targetIdx < 0) {
      return;
    }
    try {
      scroller.scrollToIndex(targetIdx, false, ScrollAlign.END);
    } catch (_err) {
      // Fallback handled by scrollEdge below.
    }
    try {
      scroller.scrollEdge(Edge.Bottom);
    } catch (_err) {
      // Ignore if scroller detached during unmount.
    }
  }

  public start(explicitUserJump: boolean): void {
    this.clearTimer();
    this.gen += 1;
    const token = this.gen;
    this.active = true;
    this.stableAtEndPasses = 0;
    this.lastOffsetY = Number.NaN;
    this.gracePassesRemaining = explicitUserJump ? MAX_EXPLICIT_GRACE_PASSES : MAX_AUTO_GRACE_PASSES;
    this.requiredStablePasses = explicitUserJump ? 2 : 1;

    if (!this.host.isStillValid()) {
      this.active = false;
      return;
    }
    const targetIdx = this.host.getTargetIndex();
    if (targetIdx < 0) {
      this.active = false;
      this.host.onSettled(true);
      return;
    }
    const scroller = this.host.getScroller();
    this.snapToTarget(scroller, targetIdx);
    this.lastOffsetY = readScrollerOffsetY(scroller);

    const framePasses = explicitUserJump ? 2 : 1;
    const delays = explicitUserJump ? EXPLICIT_JUMP_CHECK_DELAYS_MS : AUTO_FOLLOW_CHECK_DELAYS_MS;
    this.scheduleFramePass(token, framePasses, delays);
  }

  private scheduleFramePass(token: number, remainingFrames: number, delays: number[]): void {
    if (token !== this.gen || !this.active) {
      return;
    }
    const runFrame = (): void => {
      if (token !== this.gen || !this.active) {
        return;
      }
      if (!this.host.isStillValid()) {
        this.cancel();
        if (this.host.onCancelled !== undefined) {
          this.host.onCancelled();
        }
        return;
      }
      const targetIdx = this.host.getTargetIndex();
      if (targetIdx < 0) {
        this.finish(token, true);
        return;
      }
      const scroller = this.host.getScroller();
      const atEnd = isScrollerTrulyAtBottom(scroller, targetIdx);
      const curY = readScrollerOffsetY(scroller);
      const offsetMoved = Number.isFinite(curY) &&
        Number.isFinite(this.lastOffsetY) &&
        Math.abs(curY - this.lastOffsetY) > 1;
      if (!atEnd || offsetMoved || remainingFrames > 1) {
        this.snapToTarget(scroller, targetIdx);
      }
      this.lastOffsetY = readScrollerOffsetY(scroller);

      if (remainingFrames > 1) {
        this.scheduleFramePass(token, remainingFrames - 1, delays);
      } else {
        this.scheduleTimedPass(token, delays, 0);
      }
    };

    const uiCtx = this.host.getUIContext();
    if (uiCtx !== null) {
      try {
        uiCtx.postFrameCallback(new BottomScrollSettlerFrameCallback(runFrame));
        return;
      } catch (_err) {
        // Fallback to short timer when UIContext is detached or unavailable in headless tests.
      }
    }
    this.clearTimer();
    this.timerId = setTimeout((): void => {
      this.timerId = -1;
      runFrame();
    }, 16);
  }

  private scheduleTimedPass(token: number, delays: number[], idx: number): void {
    if (token !== this.gen || !this.active) {
      return;
    }
    const delayMs = idx < delays.length ? delays[idx] : EXTRA_GRACE_DELAY_MS;
    const prevDelay = idx > 0 && idx < delays.length ? delays[idx - 1] : 0;
    const waitMs = idx < delays.length ? Math.max(16, delayMs - prevDelay) : EXTRA_GRACE_DELAY_MS;
    this.clearTimer();
    this.timerId = setTimeout((): void => {
      this.timerId = -1;
      if (token !== this.gen || !this.active) {
        return;
      }
      if (!this.host.isStillValid()) {
        this.cancel();
        if (this.host.onCancelled !== undefined) {
          this.host.onCancelled();
        }
        return;
      }
      const targetIdx = this.host.getTargetIndex();
      if (targetIdx < 0) {
        this.finish(token, true);
        return;
      }
      const scroller = this.host.getScroller();
      const atEnd = isScrollerTrulyAtBottom(scroller, targetIdx);
      const curY = readScrollerOffsetY(scroller);
      const offsetMoved = Number.isFinite(curY) &&
        Number.isFinite(this.lastOffsetY) &&
        Math.abs(curY - this.lastOffsetY) > 1;

      if (atEnd && !offsetMoved) {
        this.stableAtEndPasses += 1;
        this.lastOffsetY = curY;
        if (this.stableAtEndPasses >= this.requiredStablePasses) {
          this.finish(token, true);
          return;
        }
      } else {
        this.stableAtEndPasses = 0;
        this.snapToTarget(scroller, targetIdx);
        this.lastOffsetY = readScrollerOffsetY(scroller);
      }

      if (idx + 1 < delays.length) {
        this.scheduleTimedPass(token, delays, idx + 1);
      } else if ((!atEnd || offsetMoved) && this.gracePassesRemaining > 0) {
        this.gracePassesRemaining -= 1;
        this.scheduleTimedPass(token, delays, delays.length);
      } else {
        this.finish(token, isScrollerTrulyAtBottom(scroller, targetIdx));
      }
    }, waitMs);
  }

  private finish(token: number, atBottom: boolean): void {
    if (token !== this.gen) {
      return;
    }
    this.active = false;
    this.clearTimer();
    this.host.onSettled(atBottom);
  }
}

/**
 * High-legibility floating scroll-to-latest circular button shared across main `StreamStage`
 * and subagent/peer `StageScopedRowsList`.
 *
 * Unlike top-header `OrbitHeaderIconButton` (which rests on an opaque-to-feathered canvas veil),
 * this button floats directly over dense scrolling Markdown/code/tables, so it uses a crisp
 * opaque elevated surface (`ORBIT_COLOR.overlay`), hairline rim, soft elevation shadow, and
 * high-contrast `ORBIT_COLOR.iconPrimary` medium arrow glyph (zero text bleed-through).
 */
@ComponentV2
export struct OrbitJumpToBottomButton {
  @Param isGenerating: boolean = false;
  @Param @Require accessibilityLabel: Resource;
  @Param buttonSize: number = OrbitTokens.HIT_COMPACT;
  @Param triggerHaptic: boolean = true;
  @Event onAction: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  private hitExpansionOffset(): number {
    return -Math.max(0, (OrbitTokens.HIT_MIN - this.buttonSize) / 2);
  }

  private resolvedResponseRegion(): Rectangle {
    if (this.buttonSize === OrbitTokens.HIT_COMPACT) {
      return HEADER_40_TO_48_HIT_REGION;
    }
    const offset = this.hitExpansionOffset();
    const target = Math.max(OrbitTokens.HIT_MIN, this.buttonSize);
    return {
      x: offset,
      y: offset,
      width: target,
      height: target
    };
  }

  private resolvedShadow(): ShadowOptions {
    const isDark: boolean = this.store.palette.isDark;
    return {
      radius: OrbitTheme.shadowPx(
        isDark ? OrbitTokens.SHADOW_FAB_RADIUS_DARK_VP : OrbitTokens.SHADOW_FAB_RADIUS_LIGHT_VP
      ),
      color: ORBIT_COLOR.shadowFab,
      offsetX: 0,
      offsetY: OrbitTheme.shadowPx(
        isDark ? OrbitTokens.SHADOW_FAB_OFFSET_Y_DARK_VP : OrbitTokens.SHADOW_FAB_OFFSET_Y_LIGHT_VP
      )
    };
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.arrow_down'))
          .fontSize(18)
          .minFontScale(1)
          .maxFontScale(1)
          .fontWeight(FontWeight.Medium)
          .fontColor([ORBIT_COLOR.iconPrimary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .accessibilityLevel('no')
      }
      .id('orbit_jump_to_bottom_btn')
      .width(this.buttonSize)
      .height(this.buttonSize)
      .padding(0)
      .backgroundColor(ORBIT_COLOR.overlay)
      .border({
        width: OrbitTokens.HAIRLINE,
        color: ORBIT_COLOR.borderDefault
      })
      .shadow(this.resolvedShadow())
      .hoverEffect(HoverEffect.Highlight)
      .clickEffect(
        this.shellStore.reducedMotion
          ? null
          : { level: ClickEffectLevel.LIGHT, scale: 0.93 }
      )
      .responseRegion(this.resolvedResponseRegion())
      .accessibilityGroup(true)
      .accessibilityText(this.accessibilityLabel)
      .onClick((): void => {
        if (shouldSuppressDrawerSwipeClick()) {
          return;
        }
        if (this.triggerHaptic) {
          this.store.triggerHapticPreset('selection');
        }
        this.onAction();
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

      if (this.isGenerating) {
        OrbitSpinner({
          spinnerSize: Math.max(24, this.buttonSize - 6),
          strokeWidth: 1.8,
          tone: 'secondary',
          ringOpacity: 0.72
        })
          .hitTestBehavior(HitTestMode.None)
          .transition(
            this.shellStore.reducedMotion
              ? TransitionEffect.IDENTITY
              : TransitionEffect.OPACITY.animation({ duration: 160, curve: Curve.EaseOut })
          )
      }
    }
    .width(this.buttonSize)
    .height(this.buttonSize)
    .clip(false)
    .responseRegion(this.resolvedResponseRegion())
  }
}

/**
 * Vertically inset native `ScrollBar` without child thumb nodes.
 *
 * ArkUI's API 12+ default canvas-painted `ScrollBar` draws across its entire frame rect and
 * ignores its own `.padding({ top, bottom })`. Wrapping it inside a padded, hit-test-transparent
 * `Column` constrains the actual `ScrollBar` layout bounds strictly between `topInsetVp` and
 * `bottomInsetVp` while keeping native HarmonyOS 7 drag/hover/auto-fade behavior intact.
 */
@ComponentV2
export struct OrbitInsetScrollBar {
  @Param @Require scroller: Scroller;
  @Param state: BarState = BarState.Auto;
  @Param topInsetVp: number = 0;
  @Param bottomInsetVp: number = 0;

  build() {
    Column() {
      ScrollBar({
        scroller: this.scroller,
        direction: ScrollBarDirection.Vertical,
        state: this.state
      })
        .layoutWeight(1)
    }
    .height('100%')
    .padding({
      top: Math.max(0, this.topInsetVp),
      bottom: Math.max(0, this.bottomInsetVp)
    })
    .alignItems(HorizontalAlign.End)
    .hitTestBehavior(HitTestMode.Transparent)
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

/**
 * Desktop-parity orbital comet spinner (`apps/desktop/src/components/ui/orbit-spinner.tsx`):
 * - Whisper-light 14% full orbital track + 90° tapered gradient comet arc (`5% -> 55% -> 100%`).
 * - Pure RenderService GPU `rotate` animation (`850ms` linear infinite, zero JS frame callbacks).
 * - Under `reducedMotion`, replaces rotation with a calm opacity pulse (`2.4s` full cycle).
 */
@ReusableV2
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
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private isAttached: boolean = false;
  private motionTimerId: number = -1;

  private isVisibleOnScreen: boolean = true;

  private clearMotionTimer(): void {
    if (this.motionTimerId !== -1) {
      clearTimeout(this.motionTimerId);
      this.motionTimerId = -1;
    }
  }

  private scheduleMotionStart(): void {
    this.clearMotionTimer();
    if (!this.isAttached) {
      return;
    }
    this.motionTimerId = setTimeout((): void => {
      this.motionTimerId = -1;
      if (!this.isAttached) {
        return;
      }
      this.startMotion();
    }, 0);
  }

  private resolvedStrokeWidth(): number {
    if (this.strokeWidth > 0) {
      return this.strokeWidth;
    }
    if (this.spinnerSize >= 24) {
      return 2.0;
    }
    return Math.max(1.4, Math.round(this.spinnerSize * 0.115 * 10) / 10);
  }

  private stopMotion(animateReset: boolean = true): void {
    if (this.spinAngle === 0 && this.pulseOpacity === 1) {
      return;
    }
    if (!animateReset) {
      this.spinAngle = 0;
      this.pulseOpacity = 1;
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applySyncUiUpdateSafely((): void => {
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
    if (!this.isAttached || !this.isVisibleOnScreen || this.store.isAppInBackground) {
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      const fpsRange: ExpectedFrameRateRange = { expected: 30, min: 15, max: 60 };
      if (this.shellStore.reducedMotion) {
        uiCtx.animateTo(
          {
            duration: 1200,
            curve: Curve.EaseInOut,
            iterations: -1,
            playMode: PlayMode.Alternate,
            expectedFrameRateRange: fpsRange
          },
          (): void => {
            applySyncUiUpdateSafely((): void => {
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
            playMode: PlayMode.Normal,
            expectedFrameRateRange: fpsRange
          },
          (): void => {
            applySyncUiUpdateSafely((): void => {
              this.spinAngle = 360;
            });
          }
        );
      }
    } catch (err) {
      orbitLogWarn('OrbitSpinner', 'Failed to start spinner animation', err as Object);
    }
  }

  @Monitor('shellStore.reducedMotion', 'store.isAppInBackground')
  onReducedMotionChanged(_mon: IMonitor): void {
    if (!this.isAttached) {
      return;
    }
    if (this.store.isAppInBackground) {
      this.clearMotionTimer();
      this.stopMotion(true);
      return;
    }
    this.scheduleMotionStart();
  }

  aboutToReuse(): void {
    this.isAttached = true;
    this.scheduleMotionStart();
  }

  aboutToRecycle(): void {
    this.clearMotionTimer();
    this.isAttached = false;
    this.stopMotion(false);
  }

  aboutToDisappear(): void {
    this.clearMotionTimer();
    this.isAttached = false;
    this.stopMotion(false);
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
          .onVisibleAreaChange([0.0, 0.01], (isExpanding: boolean, currentRatio: number): void => {
            const visible = isExpanding && currentRatio > 0;
            if (visible !== this.isVisibleOnScreen) {
              this.isVisibleOnScreen = visible;
              if (visible) {
                this.scheduleMotionStart();
              } else {
                this.clearMotionTimer();
                this.stopMotion(false);
              }
            }
          })
          .onAppear((): void => {
            this.isAttached = true;
            this.scheduleMotionStart();
          })
          .onDisAppear((): void => {
            this.clearMotionTimer();
            this.isAttached = false;
            this.stopMotion(false);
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
          this.scheduleMotionStart();
        })
        .onDisAppear((): void => {
          this.clearMotionTimer();
          this.isAttached = false;
          this.stopMotion(false);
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
  icon?: OrbitSymbolSource;
  symbol?: OrbitSymbolSource;
  symbolWeight?: FontWeight;
  iconColor: ResourceColor;
  label: ResourceStr;
  labelColor?: ResourceColor;
  labelInfo?: ResourceStr;
  labelInfoMaxLines?: number;
  trailingText?: ResourceStr;
  selected?: boolean;
  iconSize?: number;
  minRowHeight?: number;
}

@ComponentV2
export struct OrbitMenuActionRow {
  @Param icon: OrbitSymbolSource | undefined = undefined;
  @Param symbol: OrbitSymbolSource | undefined = undefined;
  @Param symbolWeight: FontWeight = FontWeight.Normal;
  @Param @Require iconColor: ResourceColor;
  @Param @Require label: ResourceStr;
  @Param labelColor: ResourceColor | undefined = undefined;
  @Param labelInfo: ResourceStr | undefined = undefined;
  @Param labelInfoMaxLines: number = 1;
  @Param trailingText: ResourceStr | undefined = undefined;
  @Param selected: boolean = false;
  @Param iconSize: number = OrbitTokens.MENU_SYMBOL_SIZE;
  @Param minRowHeight: number = OrbitTokens.MENU_ITEM_MIN_HEIGHT;

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.symbol !== undefined) {
          OrbitIcon({
            icon: this.symbol,
            iconSize: this.iconSize,
            iconColor: this.iconColor,
            iconWeight: this.symbolWeight
          })
        } else if (this.icon !== undefined) {
          OrbitIcon({
            icon: this.icon,
            iconSize: this.iconSize,
            iconColor: this.iconColor,
            iconWeight: this.symbolWeight
          })
        }
      }
      .width(OrbitTokens.MENU_ICON_SLOT_SIZE)
      .height(OrbitTokens.MENU_ICON_SLOT_SIZE)
      .flexShrink(0)

      Column({ space: OrbitTokens.SPACE_MICRO }) {
        Text(this.label)
          .fontSize(13)
          .fontWeight(this.selected ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.labelColor ?? ORBIT_COLOR.fgPrimary)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(this.labelInfo !== undefined ? 1 : 2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        if (this.labelInfo !== undefined) {
          Text(this.labelInfo)
            .fontSize(11)
            .fontWeight(FontWeight.Normal)
            .fontColor(ORBIT_COLOR.fgMuted)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(this.labelInfoMaxLines)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.trailingText !== undefined) {
        Text(this.trailingText)
          .fontSize(OrbitTokens.FONT_META)
          .fontFamily(OrbitTokens.FAMILY_MONO)
          .fontFeature('"tnum" 1')
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .flexShrink(0)
      }

      if (this.selected) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(OrbitTokens.MENU_END_ICON_SIZE)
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
      top: 6,
      bottom: 6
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
 * Non-interactive section label rendered as the first child of `MenuItemGroup()`.
 * Placed directly in the group body (instead of `MenuItemGroup({ header })`, which enforces a
 * `48vp` minimum slot height and extra `12vp` horizontal inset) so headers stay compact (~26vp)
 * and pixel-flush with both `menuItemGroupDivider` (`12vp`) and `OrbitMenuActionRow` (`12vp`).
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
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: this.isFirst ? 6 : 10,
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
  @Param showLeadingContent: boolean = true;
  @Param showTrailingActions: boolean = true;
  @BuilderParam leadingContent?: () => void;
  @BuilderParam trailingActions?: () => void;
  @Event onClose: () => void = () => {};

  private get hasSubtitle(): boolean {
    return typeof this.subtitle === 'string' ? this.subtitle.length > 0 : true;
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.leadingContent !== undefined && this.showLeadingContent) {
          Row() {
            this.leadingContent()
          }
          .flexShrink(0)
          .alignItems(VerticalAlign.Center)
        }
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          Text(this.title)
            .attributeModifier(orbitTextSheetTitle(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .constraintSize({ minWidth: 0 })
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
              .width('100%')
              .constraintSize({ minWidth: 0 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .constraintSize({ minWidth: 0 })
        .clip(true)
        .layoutWeight(1)

        if (this.trailingActions !== undefined && this.showTrailingActions) {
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
            useImmersiveMaterial: false,
            showFallbackBorder: false,
            fallbackBgColor: $r('sys.color.comp_background_tertiary'),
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

@ReusableV2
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
  @Local private copyTrigger: number = 0;
  private timerId: number = -1;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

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
          : $r('sys.symbol.doc_text_on_doc_text')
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
        .symbolEffect(
          REPLACE_WHOLE_SYMBOL_EFFECT,
          this.shellStore.reducedMotion ? 0 : this.copyTrigger
        )
    }
    .width(this.buttonSize)
    .height(this.buttonSize)
    .responseRegion(this.resolvedResponseRegion())
    .padding(0)
    .backgroundColor(Color.Transparent)
    .enabled(this.content.length > 0)
    .opacity(this.content.length > 0 ? 1 : 0.4)
    .hoverEffect(this.content.length > 0 ? HoverEffect.Highlight : HoverEffect.None)
    .clickEffect(
      this.content.length > 0 && !this.shellStore.reducedMotion
        ? { level: ClickEffectLevel.LIGHT, scale: 0.92 }
        : null
    )
    .accessibilityText(this.accessibilityLabel)
    .onClick((): void => {
      if (this.content.length === 0 || shouldSuppressDrawerSwipeClick()) {
        return;
      }
      this.store.copyToClipboard(this.content, this.toastLabel);
      this.copied = true;
      this.copyTrigger += 1;
      this.clearCopiedTimer();
      this.timerId = setTimeout((): void => {
        this.copied = false;
        this.copyTrigger += 1;
        this.timerId = -1;
      }, 1600);
    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
  }
}

export interface OrbitSelectOption {
  id: string;
  label: ResourceStr;
  selected: boolean;
  provider?: string;
}

/**
 * Compact scrollable option picker popover aligned with `ModelPickerSheet` density
 * (`34vp` row height, `13fp` label, `13vp` checkmark, `280vp` default max height).
 * Pass `{ builder: this.render...Popover(), ... }` directly as an object literal to
 * `.bindPopup(...)` (never wrap `@Builder` calls in a TS helper function, or ArkTS
 * will execute the builder eagerly during `build()`).
 */
@ComponentV2
export struct OrbitOptionsPopover {
  @Param @Require options: OrbitSelectOption[];
  @Param menuWidth: number = OrbitTokens.MENU_WIDTH_SIDEBAR;
  @Param maxHeightVp: number = OrbitTokens.MENU_MAX_HEIGHT;
  @Param emptyLabel: ResourceStr | undefined = undefined;
  @Event onSelect: (id: string) => void = (_id: string): void => {};

  build() {
    Column({ space: 0 }) {
      Scroll() {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (this.options.length === 0) {
            if (this.emptyLabel !== undefined) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                Text(this.emptyLabel)
                  .fontSize(13)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
              }
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_MIN_HEIGHT })
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: 6,
                bottom: 6
              })
              .alignItems(VerticalAlign.Center)
            }
          } else {
            Repeat<OrbitSelectOption>(this.options)
              .each((ri: RepeatItem<OrbitSelectOption>): void => {
                Button({ type: ButtonType.Normal, stateEffect: true }) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    if (ri.item.provider !== undefined && ri.item.provider.length > 0) {
                      OrbitProviderBrandIcon({ provider: ri.item.provider, iconSize: 14 })
                    }

                    Text(ri.item.label)
                      .fontSize(13)
                      .fontWeight(ri.item.selected ? FontWeight.Medium : FontWeight.Normal)
                      .fontColor(ri.item.selected ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgPrimary)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)

                    if (ri.item.selected) {
                      SymbolGlyph($r('sys.symbol.checkmark'))
                        .fontSize(OrbitTokens.MENU_END_ICON_SIZE)
                        .fontWeight(FontWeight.Medium)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.accentPrimary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .flexShrink(0)
                    }
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_MIN_HEIGHT })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: 6,
                  bottom: 6
                })
                .borderRadius(10)
                .attributeModifier(
                  orbitInteractiveRowBg(
                    ri.item.selected ? ORBIT_COLOR.subtleSurface : Color.Transparent,
                    ORBIT_COLOR.headerBtnPressed
                  )
                )
                .hoverEffect(HoverEffect.Highlight)
                .accessibilitySelected(ri.item.selected)
                .onClick((): void => {
                  this.onSelect(ri.item.id);
                })
              })
              .key((opt: OrbitSelectOption, idx: number): string => `${idx}_${opt.id}`)
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
      }
      .align(Alignment.TopStart)
      .width('100%')
      .constraintSize({ maxHeight: this.maxHeightVp })
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width(this.menuWidth)
    .padding({
      top: OrbitTokens.MENU_CONTAINER_PADDING,
      bottom: OrbitTokens.MENU_CONTAINER_PADDING
    })
  }
}
