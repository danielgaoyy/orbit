import { UIContext, UIUtils } from '@kit.ArkUI';
import {
  DARK_PALETTE,
  LIGHT_PALETTE,
  ORBIT_DEFAULT_THEME,
  OrbitSurfaceModifier,
  OrbitThemePalette,
  OrbitTokens,
  orbitSurface,
  resolveOrbitPalette
} from './OrbitTokens';

export {
  DARK_PALETTE,
  LIGHT_PALETTE,
  ORBIT_DEFAULT_THEME,
  OrbitThemePalette,
  OrbitTokens,
  resolveOrbitPalette
};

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
    duration: 180,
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

  public static disclosureTransition(reducedMotion: boolean): TransitionEffect {
    if (reducedMotion) {
      return TransitionEffect.IDENTITY;
    }
    return TransitionEffect.asymmetric(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: -6 }))
        .animation({ duration: 180, curve: Curve.FastOutSlowIn }),
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: -4 }))
        .animation({ duration: 130, curve: Curve.EaseOut })
    );
  }

  public static raisedCard(palette: OrbitThemePalette): OrbitSurfaceModifier {
    const quietShadow: ShadowOptions = palette.isDark
      ? { radius: 8, color: '#28000000', offsetX: 0, offsetY: 1 }
      : { radius: 8, color: '#0B14161D', offsetX: 0, offsetY: 1 };
    return orbitSurface(
      palette.listCard,
      palette.hairline,
      OrbitTokens.HAIRLINE,
      quietShadow
    );
  }

  public static dockedCard(palette: OrbitThemePalette): OrbitSurfaceModifier {
    // Precision restrained elevation matching Desktop `.composer-surface` (~4.3% light / quiet dark rim)
    const composerShadow: ShadowOptions = palette.isDark
      ? { radius: 12, color: '#2E000000', offsetX: 0, offsetY: 2 }
      : { radius: 10, color: '#0B14161D', offsetX: 0, offsetY: 1 };
    return orbitSurface(
      palette.listCard,
      palette.borderDefault,
      OrbitTokens.HAIRLINE,
      composerShadow
    );
  }

  public static recessedWell(palette: OrbitThemePalette): OrbitSurfaceModifier {
    return orbitSurface(
      palette.recessed,
      palette.hairline,
      OrbitTokens.HAIRLINE
    );
  }

  public static overlayPopover(palette: OrbitThemePalette): OrbitSurfaceModifier {
    return orbitSurface(
      palette.overlay,
      palette.borderDefault,
      OrbitTokens.HAIRLINE,
      ShadowStyle.OUTER_DEFAULT_MD
    );
  }
}
