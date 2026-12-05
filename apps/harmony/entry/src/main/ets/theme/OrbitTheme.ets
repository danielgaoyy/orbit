import { UIContext, UIUtils } from '@kit.ArkUI';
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

// Calibrated Orbital Quiet Precision shadow alphas (~4.3% cool-slate light / quiet black dark).
// Kept verbatim until dedicated dual-mode `orbit_shadow_*` color.json tokens are added.
const SHADOW_COLOR_RAISED_LIGHT: string = '#0B14161D';
const SHADOW_COLOR_RAISED_DARK: string = '#28000000';
const SHADOW_COLOR_DOCKED_LIGHT: string = '#0B14161D';
const SHADOW_COLOR_DOCKED_DARK: string = '#2E000000';

export interface OrbitMotionConfig {
  duration: number;
  curve: Curve;
}

export class OrbitTheme {
  public static readonly MOTION_FAST: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_FAST,
    curve: Curve.FastOutSlowIn
  };

  public static readonly MOTION_UI: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_UI,
    curve: Curve.FastOutSlowIn
  };

  public static readonly MOTION_DISCLOSURE: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_DISCLOSURE,
    curve: Curve.FastOutSlowIn
  };

  public static readonly MOTION_OVERLAY: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_OVERLAY,
    curve: Curve.FastOutSlowIn
  };

  public static readonly MOTION_PANEL: OrbitMotionConfig = {
    duration: OrbitTokens.DUR_PANEL,
    curve: Curve.FastOutSlowIn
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
  private static cachedRaisedCardLight: OrbitSurfaceModifier | null = null;
  private static cachedRaisedCardDark: OrbitSurfaceModifier | null = null;
  private static cachedDockedCardLight: OrbitSurfaceModifier | null = null;
  private static cachedDockedCardDark: OrbitSurfaceModifier | null = null;
  private static cachedRecessedWell: OrbitSurfaceModifier | null = null;
  private static cachedOverlayPopover: OrbitSurfaceModifier | null = null;

  private static syncShadowCacheDensity(): number {
    const density = orbitResolveThemeDisplayDensity();
    if (OrbitTheme.cachedShadowDensity !== density) {
      OrbitTheme.cachedShadowDensity = density;
      OrbitTheme.cachedRaisedCardLight = null;
      OrbitTheme.cachedRaisedCardDark = null;
      OrbitTheme.cachedDockedCardLight = null;
      OrbitTheme.cachedDockedCardDark = null;
    }
    return density;
  }

  private static shadowPx(vp: number, density: number): number {
    if (vp <= 0) {
      return 0;
    }
    return Math.max(1, Math.round(vp * density));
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
      color: palette.isDark ? SHADOW_COLOR_RAISED_DARK : SHADOW_COLOR_RAISED_LIGHT,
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
    // Precision restrained elevation matching Desktop `.composer-surface` (~4.3% light / quiet dark rim)
    const composerShadow: ShadowOptions = {
      radius: OrbitTheme.shadowPx(
        palette.isDark ? OrbitTokens.SHADOW_DOCKED_RADIUS_DARK_VP : OrbitTokens.SHADOW_DOCKED_RADIUS_LIGHT_VP,
        density
      ),
      color: palette.isDark ? SHADOW_COLOR_DOCKED_DARK : SHADOW_COLOR_DOCKED_LIGHT,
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

  public static raisedCard(palette: OrbitThemePalette): OrbitSurfaceModifier {
    const density = OrbitTheme.syncShadowCacheDensity();
    if (palette === LIGHT_PALETTE) {
      if (OrbitTheme.cachedRaisedCardLight === null) {
        OrbitTheme.cachedRaisedCardLight = OrbitTheme.buildRaisedCard(LIGHT_PALETTE, density);
      }
      return OrbitTheme.cachedRaisedCardLight;
    }
    if (palette === DARK_PALETTE) {
      if (OrbitTheme.cachedRaisedCardDark === null) {
        OrbitTheme.cachedRaisedCardDark = OrbitTheme.buildRaisedCard(DARK_PALETTE, density);
      }
      return OrbitTheme.cachedRaisedCardDark;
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
    if (palette === LIGHT_PALETTE || palette === DARK_PALETTE) {
      if (OrbitTheme.cachedOverlayPopover === null) {
        OrbitTheme.cachedOverlayPopover = orbitSurface(
          LIGHT_PALETTE.overlay,
          LIGHT_PALETTE.borderDefault,
          OrbitTokens.HAIRLINE,
          ShadowStyle.OUTER_DEFAULT_MD
        );
      }
      return OrbitTheme.cachedOverlayPopover;
    }
    return orbitSurface(
      palette.overlay,
      palette.borderDefault,
      OrbitTokens.HAIRLINE,
      ShadowStyle.OUTER_DEFAULT_MD
    );
  }
}
