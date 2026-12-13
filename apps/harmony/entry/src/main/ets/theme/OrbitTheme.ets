import { curves, UIContext, UIUtils } from '@kit.ArkUI';
import { orbitResolveThemeDisplayDensity } from '../model/OrbitWindowTheme';
import {
  DARK_PALETTE,
  LIGHT_PALETTE,
  ORBIT_DEFAULT_THEME,
  OrbitSurfaceModifier,
  OrbitThemePalette,
  OrbitTokens,
  orbitSurface,
  orbitSwitchPointColor,
  resolveOrbitPalette
} from './OrbitTokens';

export {
  DARK_PALETTE,
  LIGHT_PALETTE,
  ORBIT_DEFAULT_THEME,
  OrbitThemePalette,
  OrbitTokens,
  orbitSwitchPointColor,
  resolveOrbitPalette
};

function resolveHarmonySpringCurve(response: number, dampingFraction: number, responsive: boolean): Curve | ICurve {
  try {
    return responsive
      ? curves.responsiveSpringMotion(response, dampingFraction)
      : curves.springMotion(response, dampingFraction);
  } catch (_err) {
    return Curve.FastOutSlowIn;
  }
}

let cachedJumpToLatestTransition: TransitionEffect | null = null;

/**
 * Shared cached enter/exit transition for the floating jump-to-latest button across
 * `StreamStage` and `StageScopedRowsList` (zero per-`build()` allocation).
 */
export function resolveJumpToLatestTransition(reducedMotion: boolean): TransitionEffect {
  if (reducedMotion) {
    return TransitionEffect.IDENTITY;
  }
  if (cachedJumpToLatestTransition === null) {
    cachedJumpToLatestTransition = TransitionEffect.asymmetric(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 12 }))
        .combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
        .animation({
          duration: OrbitTokens.DUR_DISCLOSURE,
          curve: resolveHarmonySpringCurve(0.28, 0.90, true)
        }),
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 8 }))
        .combine(TransitionEffect.scale({ x: 0.95, y: 0.95 }))
        .animation({
          duration: OrbitTokens.DUR_EXIT,
          curve: Curve.EaseOut
        })
    );
  }
  return cachedJumpToLatestTransition;
}

export interface OrbitMotionConfig {
  duration: number;
  curve: Curve | ICurve;
}

export class OrbitTheme {
  public static readonly MOTION_FAST: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_FAST,
    curve: resolveHarmonySpringCurve(0.22, 0.94, true)
  };

  public static readonly MOTION_UI: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_UI,
    curve: resolveHarmonySpringCurve(0.26, 0.92, true)
  };

  public static readonly MOTION_DISCLOSURE: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_DISCLOSURE,
    curve: resolveHarmonySpringCurve(0.32, 0.90, false)
  };

  public static readonly MOTION_OVERLAY: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_OVERLAY,
    curve: resolveHarmonySpringCurve(0.30, 0.90, true)
  };

  public static readonly MOTION_PANEL: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_PANEL,
    curve: resolveHarmonySpringCurve(0.36, 0.90, false)
  };

  public static readonly MOTION_ZERO: OrbitMotionConfig = {
    duration: 0,
    curve: Curve.Linear
  };

  public static readonly MOTION_EXIT: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_EXIT,
    curve: Curve.EaseOut
  };

  public static resolveMotion(base: OrbitMotionConfig, reducedMotion: boolean): OrbitMotionConfig {
    if (reducedMotion) {
      return OrbitTheme.MOTION_ZERO;
    }
    return base;
  }

  public static resolveDuration(durationMs: number, reducedMotion: boolean): number {
    if (reducedMotion) {
      return 0;
    }
    return durationMs;
  }

  /**
   * ArkUI V2 disclosure animation primitive:
   * Flushes any pre-existing dirty UI state first, then applies `mutate` synchronously via
   * `UIUtils.applySync` inside `uiContext.animateTo(...)` so outer containers, `ListItem`
   * siblings, chevrons, and `.transition(...)` bodies interpolate smoothly on both expand and collapse.
   */
  public static animateDisclosure(
    uiContext: UIContext | null | undefined,
    reducedMotion: boolean,
    mutate: () => void
  ): void {
    const motion = OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, reducedMotion);
    if (motion.duration <= 0 || uiContext === null || uiContext === undefined) {
      mutate();
      return;
    }
    try {
      UIUtils.flushUIUpdates();
      uiContext.animateTo(motion, () => {
        UIUtils.applySync(mutate);
      });
    } catch (_err) {
      mutate();
    }
  }

  private static cachedDisclosureTransition: TransitionEffect | null = null;
  private static cachedShadowDensity: number = -1;
  private static cachedRaisedCard: OrbitSurfaceModifier | null = null;
  private static cachedDockedCardLight: OrbitSurfaceModifier | null = null;
  private static cachedDockedCardDark: OrbitSurfaceModifier | null = null;
  private static cachedRecessedWell: OrbitSurfaceModifier | null = null;
  private static cachedOverlayPopover: OrbitSurfaceModifier | null = null;

  private static syncShadowCacheDensity(): number {
    const density = orbitResolveThemeDisplayDensity();
    if (OrbitTheme.cachedShadowDensity !== density) {
      OrbitTheme.cachedShadowDensity = density;
      OrbitTheme.cachedRaisedCard = null;
      OrbitTheme.cachedDockedCardLight = null;
      OrbitTheme.cachedDockedCardDark = null;
      OrbitTheme.cachedOverlayPopover = null;
    }
    return density;
  }

  public static shadowPx(vp: number, density?: number): number {
    if (vp <= 0) {
      return 0;
    }
    const resolvedDensity: number =
      density !== undefined ? density : orbitResolveThemeDisplayDensity();
    return Math.max(1, Math.round(vp * resolvedDensity));
  }

  public static disclosureTransition(reducedMotion: boolean): TransitionEffect {
    if (reducedMotion) {
      return TransitionEffect.IDENTITY;
    }
    if (OrbitTheme.cachedDisclosureTransition === null) {
      OrbitTheme.cachedDisclosureTransition = TransitionEffect.asymmetric(
        TransitionEffect.OPACITY
          .combine(TransitionEffect.translate({ y: -6 }))
          .animation({
            duration: OrbitTheme.MOTION_DISCLOSURE.duration,
            curve: OrbitTheme.MOTION_DISCLOSURE.curve
          }),
        TransitionEffect.OPACITY
          .combine(TransitionEffect.translate({ y: -4 }))
          .animation({
            duration: OrbitTheme.MOTION_EXIT.duration,
            curve: OrbitTheme.MOTION_EXIT.curve
          })
      );
    }
    return OrbitTheme.cachedDisclosureTransition;
  }

  private static buildRaisedCard(
    palette: OrbitThemePalette,
    density: number
  ): OrbitSurfaceModifier {
    const quietShadow: ShadowOptions = {
      radius: OrbitTheme.shadowPx(OrbitTokens.SHADOW_RAISED_RADIUS_VP, density),
      color: palette.shadowRaised,
      offsetX: 0,
      offsetY: OrbitTheme.shadowPx(OrbitTokens.SHADOW_RAISED_OFFSET_Y_VP, density)
    };
    return orbitSurface(
      palette.listCard,
      palette.hairline,
      OrbitTokens.HAIRLINE,
      quietShadow
    );
  }

  private static buildDockedCard(
    palette: OrbitThemePalette,
    density: number
  ): OrbitSurfaceModifier {
    // Precision restrained elevation backed by dual-mode `$r('app.color.orbit_shadow_docked')`.
    const composerShadow: ShadowOptions = {
      radius: OrbitTheme.shadowPx(
        palette.isDark ? OrbitTokens.SHADOW_DOCKED_RADIUS_DARK_VP : OrbitTokens.SHADOW_DOCKED_RADIUS_LIGHT_VP,
        density
      ),
      color: palette.shadowDocked,
      offsetX: 0,
      offsetY: OrbitTheme.shadowPx(
        palette.isDark ? OrbitTokens.SHADOW_DOCKED_OFFSET_Y_DARK_VP : OrbitTokens.SHADOW_DOCKED_OFFSET_Y_LIGHT_VP,
        density
      )
    };
    return orbitSurface(
      palette.listCard,
      palette.borderDefault,
      OrbitTokens.HAIRLINE,
      composerShadow
    );
  }

  private static buildOverlayPopover(
    palette: OrbitThemePalette,
    density: number
  ): OrbitSurfaceModifier {
    const popoverShadow: ShadowOptions = {
      radius: OrbitTheme.shadowPx(OrbitTokens.SHADOW_POPOVER_RADIUS_VP, density),
      color: palette.shadowPopover,
      offsetX: 0,
      offsetY: OrbitTheme.shadowPx(OrbitTokens.SHADOW_POPOVER_OFFSET_Y_VP, density)
    };
    return orbitSurface(
      palette.overlay,
      palette.borderDefault,
      OrbitTokens.HAIRLINE,
      popoverShadow
    );
  }

  public static raisedCard(palette: OrbitThemePalette): OrbitSurfaceModifier {
    const density = OrbitTheme.syncShadowCacheDensity();
    if (palette === LIGHT_PALETTE || palette === DARK_PALETTE) {
      if (OrbitTheme.cachedRaisedCard === null) {
        OrbitTheme.cachedRaisedCard = OrbitTheme.buildRaisedCard(LIGHT_PALETTE, density);
      }
      return OrbitTheme.cachedRaisedCard;
    }
    return OrbitTheme.buildRaisedCard(palette, density);
  }

  public static dockedCard(palette: OrbitThemePalette): OrbitSurfaceModifier {
    const density = OrbitTheme.syncShadowCacheDensity();
    if (palette === LIGHT_PALETTE) {
      if (OrbitTheme.cachedDockedCardLight === null) {
        OrbitTheme.cachedDockedCardLight = OrbitTheme.buildDockedCard(LIGHT_PALETTE, density);
      }
      return OrbitTheme.cachedDockedCardLight;
    }
    if (palette === DARK_PALETTE) {
      if (OrbitTheme.cachedDockedCardDark === null) {
        OrbitTheme.cachedDockedCardDark = OrbitTheme.buildDockedCard(DARK_PALETTE, density);
      }
      return OrbitTheme.cachedDockedCardDark;
    }
    return OrbitTheme.buildDockedCard(palette, density);
  }

  public static recessedWell(palette: OrbitThemePalette): OrbitSurfaceModifier {
    if (palette === LIGHT_PALETTE || palette === DARK_PALETTE) {
      if (OrbitTheme.cachedRecessedWell === null) {
        OrbitTheme.cachedRecessedWell = orbitSurface(
          LIGHT_PALETTE.recessed,
          LIGHT_PALETTE.hairline,
          OrbitTokens.HAIRLINE
        );
      }
      return OrbitTheme.cachedRecessedWell;
    }
    return orbitSurface(
      palette.recessed,
      palette.hairline,
      OrbitTokens.HAIRLINE
    );
  }

  public static overlayPopover(palette: OrbitThemePalette): OrbitSurfaceModifier {
    const density = OrbitTheme.syncShadowCacheDensity();
    if (palette === LIGHT_PALETTE || palette === DARK_PALETTE) {
      if (OrbitTheme.cachedOverlayPopover === null) {
        OrbitTheme.cachedOverlayPopover = OrbitTheme.buildOverlayPopover(LIGHT_PALETTE, density);
      }
      return OrbitTheme.cachedOverlayPopover;
    }
    return OrbitTheme.buildOverlayPopover(palette, density);
  }
}
