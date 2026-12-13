import { LengthMetricsUnit, UIContext, UIUtils } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { OrbitTheme, OrbitTokens } from '../../theme/OrbitTheme';
import { ORBIT_COLOR } from '../../theme/OrbitTokens';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitHapticPreset } from '../../model/OrbitDeviceBridge';
import { ThinkingOptionSpecDto, formatEffortLabel, formatShortEffortLabel } from '../../model/OrbitTypes';
import {
  ORBIT_EFFORT_AURORA_EXPECTED_FPS,
  ORBIT_EFFORT_AURORA_MAX_FPS,
  ORBIT_EFFORT_AURORA_MIN_FPS,
  ORBIT_EFFORT_SLIDER_HEIGHT_VP,
  ORBIT_EFFORT_SLIDER_ROOT_HEIGHT_VP,
  ORBIT_EFFORT_THUMB_HEIGHT_VP,
  ORBIT_EFFORT_THUMB_WIDTH_VP,
  ORBIT_EFFORT_TRACK_INSET_VP,
  OrbitEffortVisualTier,
  effortIndexToFraction,
  effortTierUsesAuroraField,
  effortTierUsesStarfield,
  findEffortOptionIndex,
  fractionToNearestEffortIndex,
  isEffortStopCoveredByThumb,
  isPeakHapticEffortStop,
  normalizeEffortSliderSlug,
  resolveEffortFillWidthVp,
  resolveEffortThumbCenterXVp,
  resolveEffortVisualTier,
  trackLocalXToEffortFraction
} from './OrbitEffortSliderLogic';

export interface OrbitEffortTierVisualSpec {
  readonly tier: OrbitEffortVisualTier;
  readonly fillStops: Array<[ResourceColor, number]>;
  readonly fgColor: ResourceColor;
  readonly usesAuroraField: boolean;
  readonly usesStarfield: boolean;
}

const EFFORT_TIER_QUIET: OrbitEffortTierVisualSpec = {
  tier: 'quiet',
  fillStops: [
    [$r('app.color.orbit_effort_quiet_start'), 0],
    [$r('app.color.orbit_effort_quiet_end'), 1]
  ],
  fgColor: $r('app.color.orbit_effort_quiet_fg'),
  usesAuroraField: effortTierUsesAuroraField('quiet'),
  usesStarfield: effortTierUsesStarfield('quiet')
};

const EFFORT_TIER_BALANCED: OrbitEffortTierVisualSpec = {
  tier: 'balanced',
  fillStops: [
    [$r('app.color.orbit_effort_balanced_start'), 0],
    [$r('app.color.orbit_effort_balanced_end'), 1]
  ],
  fgColor: $r('app.color.orbit_effort_balanced_fg'),
  usesAuroraField: effortTierUsesAuroraField('balanced'),
  usesStarfield: effortTierUsesStarfield('balanced')
};

const EFFORT_TIER_DEEP: OrbitEffortTierVisualSpec = {
  tier: 'deep',
  fillStops: [
    [$r('app.color.orbit_effort_deep_start'), 0],
    [$r('app.color.orbit_effort_deep_end'), 1]
  ],
  fgColor: $r('app.color.orbit_effort_deep_fg'),
  usesAuroraField: effortTierUsesAuroraField('deep'),
  usesStarfield: effortTierUsesStarfield('deep')
};

const EFFORT_TIER_INTENSE: OrbitEffortTierVisualSpec = {
  tier: 'intense',
  fillStops: [
    [$r('app.color.orbit_effort_intense_start'), 0],
    [$r('app.color.orbit_effort_intense_mid'), 0.54],
    [$r('app.color.orbit_effort_intense_end'), 1]
  ],
  fgColor: $r('app.color.orbit_effort_intense_fg'),
  usesAuroraField: effortTierUsesAuroraField('intense'),
  usesStarfield: effortTierUsesStarfield('intense')
};

const EFFORT_TIER_PEAK: OrbitEffortTierVisualSpec = {
  tier: 'peak',
  fillStops: [
    [$r('app.color.orbit_effort_peak_start'), 0],
    [$r('app.color.orbit_effort_peak_mid'), 0.52],
    [$r('app.color.orbit_effort_peak_end'), 1]
  ],
  fgColor: $r('app.color.orbit_effort_peak_fg'),
  usesAuroraField: effortTierUsesAuroraField('peak'),
  usesStarfield: effortTierUsesStarfield('peak')
};

const EFFORT_TIER_AURORA: OrbitEffortTierVisualSpec = {
  tier: 'aurora',
  fillStops: [
    [$r('app.color.orbit_effort_aurora_start'), 0],
    [$r('app.color.orbit_effort_aurora_mid'), 0.52],
    [$r('app.color.orbit_effort_aurora_end'), 1]
  ],
  fgColor: $r('app.color.orbit_effort_aurora_fg'),
  usesAuroraField: effortTierUsesAuroraField('aurora'),
  usesStarfield: effortTierUsesStarfield('aurora')
};

const EFFORT_SHEEN_STOPS: Array<[ResourceColor, number]> = [
  [$r('app.color.orbit_effort_sheen_top'), 0],
  [$r('app.color.orbit_effort_sheen_bottom'), 1]
];

// One-time baked GPU texture dimensions (in physical px).
// Soft Gaussian aurora clouds upscale smoothly via GPU bilinear filtering (~55 KB each);
// crisp micro-starfields bake at higher resolution (~129 KB each). Total process cache: ~530 KB.
const AURORA_CLOUD_TEX_W_PX: number = 288;
const AURORA_CLOUD_TEX_H_PX: number = 48;
const AURORA_STAR_TEX_W_PX: number = 540;
const AURORA_STAR_TEX_H_PX: number = 60;

// RenderService frame-rate cap for ambient aurora drift & star twinkle (saves ~75% GPU work vs 120Hz
// and allows LTPO displays to step down cleanly; zero ArkTS main-thread callbacks once launched).
const AURORA_EXPECTED_FPS_RANGE: ExpectedFrameRateRange = {
  expected: ORBIT_EFFORT_AURORA_EXPECTED_FPS,
  min: ORBIT_EFFORT_AURORA_MIN_FPS,
  max: ORBIT_EFFORT_AURORA_MAX_FPS
};

interface OrbitEffortCloudBlobSpec {
  readonly cxNorm: number;
  readonly cyNorm: number;
  readonly rxNorm: number;
  readonly ryNorm: number;
  readonly colorCore: string;
  readonly colorMid: string;
  readonly colorEdge: string;
  readonly additive: boolean;
}

const DEEP_PRIMARY_CLOUD_BLOBS: OrbitEffortCloudBlobSpec[] = [
  {
    cxNorm: 0.24, cyNorm: 0.34, rxNorm: 0.24, ryNorm: 0.82,
    colorCore: 'rgba(18, 52, 152, 0.72)', colorMid: 'rgba(20, 56, 156, 0.30)', colorEdge: 'rgba(20, 56, 156, 0)',
    additive: false
  },
  {
    cxNorm: 0.56, cyNorm: 0.68, rxNorm: 0.26, ryNorm: 0.88,
    colorCore: 'rgba(84, 72, 245, 0.76)', colorMid: 'rgba(56, 118, 255, 0.32)', colorEdge: 'rgba(56, 118, 255, 0)',
    additive: false
  },
  {
    cxNorm: 0.82, cyNorm: 0.36, rxNorm: 0.22, ryNorm: 0.84,
    colorCore: 'rgba(104, 76, 248, 0.72)', colorMid: 'rgba(92, 82, 245, 0.28)', colorEdge: 'rgba(92, 82, 245, 0)',
    additive: false
  }
];

const DEEP_CREST_CLOUD_BLOBS: OrbitEffortCloudBlobSpec[] = [
  {
    cxNorm: 0.22, cyNorm: 0.38, rxNorm: 0.22, ryNorm: 0.78,
    colorCore: 'rgba(121, 198, 255, 0.76)', colorMid: 'rgba(56, 152, 255, 0.34)', colorEdge: 'rgba(56, 152, 255, 0)',
    additive: true
  },
  {
    cxNorm: 0.52, cyNorm: 0.64, rxNorm: 0.24, ryNorm: 0.82,
    colorCore: 'rgba(136, 122, 255, 0.80)', colorMid: 'rgba(92, 82, 245, 0.34)', colorEdge: 'rgba(92, 82, 245, 0)',
    additive: true
  },
  {
    cxNorm: 0.80, cyNorm: 0.40, rxNorm: 0.22, ryNorm: 0.78,
    colorCore: 'rgba(174, 146, 255, 0.76)', colorMid: 'rgba(118, 86, 244, 0.30)', colorEdge: 'rgba(118, 86, 244, 0)',
    additive: true
  }
];

// Codex Desktop `ModelPickerPowerSliderMaxFill` palette: deep cosmic velvet valleys + electric violet clouds
const AURORA_PRIMARY_CLOUD_BLOBS: OrbitEffortCloudBlobSpec[] = [
  // Deep cosmic velvet troughs (give 3D depth contrast like Codex Desktop's dark plum-indigo folds)
  {
    cxNorm: 0.16, cyNorm: 0.36, rxNorm: 0.22, ryNorm: 0.88,
    colorCore: 'rgba(37, 14, 122, 0.90)', colorMid: 'rgba(37, 14, 122, 0.42)', colorEdge: 'rgba(37, 14, 122, 0)',
    additive: false
  },
  {
    cxNorm: 0.46, cyNorm: 0.28, rxNorm: 0.21, ryNorm: 0.84,
    colorCore: 'rgba(73, 0, 103, 0.84)', colorMid: 'rgba(54, 16, 102, 0.34)', colorEdge: 'rgba(54, 16, 102, 0)',
    additive: false
  },
  {
    cxNorm: 0.78, cyNorm: 0.70, rxNorm: 0.20, ryNorm: 0.82,
    colorCore: 'rgba(54, 16, 102, 0.80)', colorMid: 'rgba(37, 14, 122, 0.30)', colorEdge: 'rgba(37, 14, 122, 0)',
    additive: false
  },
  // Rich electric indigo & violet waves
  {
    cxNorm: 0.28, cyNorm: 0.66, rxNorm: 0.22, ryNorm: 0.84,
    colorCore: 'rgba(127, 88, 244, 0.88)', colorMid: 'rgba(102, 54, 209, 0.40)', colorEdge: 'rgba(102, 54, 209, 0)',
    additive: true
  },
  {
    cxNorm: 0.62, cyNorm: 0.56, rxNorm: 0.24, ryNorm: 0.86,
    colorCore: 'rgba(151, 0, 254, 0.80)', colorMid: 'rgba(151, 99, 241, 0.34)', colorEdge: 'rgba(151, 99, 241, 0)',
    additive: true
  },
  {
    cxNorm: 0.88, cyNorm: 0.42, rxNorm: 0.20, ryNorm: 0.82,
    colorCore: 'rgba(168, 70, 232, 0.84)', colorMid: 'rgba(151, 99, 241, 0.34)', colorEdge: 'rgba(151, 99, 241, 0)',
    additive: true
  }
];

const AURORA_CREST_CLOUD_BLOBS: OrbitEffortCloudBlobSpec[] = [
  {
    cxNorm: 0.22, cyNorm: 0.58, rxNorm: 0.21, ryNorm: 0.80,
    colorCore: 'rgba(130, 68, 248, 0.70)', colorMid: 'rgba(112, 72, 236, 0.26)', colorEdge: 'rgba(112, 72, 236, 0)',
    additive: true
  },
  {
    cxNorm: 0.54, cyNorm: 0.42, rxNorm: 0.23, ryNorm: 0.84,
    colorCore: 'rgba(176, 80, 238, 0.76)', colorMid: 'rgba(146, 88, 240, 0.30)', colorEdge: 'rgba(146, 88, 240, 0)',
    additive: true
  },
  {
    cxNorm: 0.82, cyNorm: 0.54, rxNorm: 0.22, ryNorm: 0.82,
    colorCore: 'rgba(199, 117, 233, 0.78)', colorMid: 'rgba(168, 70, 232, 0.30)', colorEdge: 'rgba(168, 70, 232, 0)',
    additive: true
  }
];

const AURORA_SPECULAR_CLOUD_BLOBS: OrbitEffortCloudBlobSpec[] = [
  {
    cxNorm: 0.28, cyNorm: 0.42, rxNorm: 0.15, ryNorm: 0.68,
    colorCore: 'rgba(212, 181, 243, 0.62)', colorMid: 'rgba(185, 147, 255, 0.22)', colorEdge: 'rgba(185, 147, 255, 0)',
    additive: true
  },
  {
    cxNorm: 0.58, cyNorm: 0.32, rxNorm: 0.17, ryNorm: 0.70,
    colorCore: 'rgba(225, 176, 255, 0.68)', colorMid: 'rgba(199, 117, 233, 0.24)', colorEdge: 'rgba(199, 117, 233, 0)',
    additive: true
  },
  {
    cxNorm: 0.80, cyNorm: 0.50, rxNorm: 0.15, ryNorm: 0.66,
    colorCore: 'rgba(236, 212, 255, 0.66)', colorMid: 'rgba(196, 158, 255, 0.20)', colorEdge: 'rgba(196, 158, 255, 0)',
    additive: true
  }
];

interface OrbitEffortAuroraTextureAtlas {
  readonly deepPrimary: image.PixelMap;
  readonly deepCrest: image.PixelMap;
  readonly auroraPrimary: image.PixelMap;
  readonly auroraCrest: image.PixelMap;
  readonly auroraSpecular: image.PixelMap;
  readonly starsLayerA: image.PixelMap;
  readonly starsLayerB: image.PixelMap;
}

let cachedAuroraTextureAtlas: OrbitEffortAuroraTextureAtlas | null = null;
let auroraTextureBakeFailed: boolean = false;

function bakeAuroraCloudTexture(blobs: OrbitEffortCloudBlobSpec[]): image.PixelMap {
  const offscreen = new OffscreenCanvas(AURORA_CLOUD_TEX_W_PX, AURORA_CLOUD_TEX_H_PX, LengthMetricsUnit.PX);
  const ctx = offscreen.getContext('2d', new RenderingContextSettings(true));
  const w = AURORA_CLOUD_TEX_W_PX;
  const h = AURORA_CLOUD_TEX_H_PX;
  ctx.clearRect(0, 0, w, h);

  for (let i = 0; i < blobs.length; i++) {
    const b = blobs[i];
    const cx = b.cxNorm * w;
    const cy = b.cyNorm * h;
    const rx = Math.max(8, b.rxNorm * w);
    const ry = Math.max(8, b.ryNorm * h);
    ctx.save();
    ctx.globalCompositeOperation = b.additive ? 'screen' : 'source-over';
    ctx.translate(cx, cy);
    ctx.scale(1, ry / rx);
    const rg = ctx.createRadialGradient(0, 0, 0, 0, 0, rx);
    rg.addColorStop(0, b.colorCore);
    rg.addColorStop(0.52, b.colorMid);
    rg.addColorStop(1, b.colorEdge);
    ctx.fillStyle = rg;
    ctx.fillRect(-rx, -rx, rx * 2, rx * 2);
    ctx.restore();
  }

  return ctx.getPixelMap(0, 0, w, h);
}

function bakeMicroStarfieldTexture(seedOffset: number, count: number): image.PixelMap {
  const offscreen = new OffscreenCanvas(AURORA_STAR_TEX_W_PX, AURORA_STAR_TEX_H_PX, LengthMetricsUnit.PX);
  const ctx = offscreen.getContext('2d', new RenderingContextSettings(true));
  const w = AURORA_STAR_TEX_W_PX;
  const h = AURORA_STAR_TEX_H_PX;
  ctx.clearRect(0, 0, w, h);

  for (let i = 0; i < count; i++) {
    const idx = i + seedOffset;
    const rx = ((Math.sin(idx * 12.9898 + 1.23) * 43758.5453) % 1 + 1) % 1;
    const ry = ((Math.sin(idx * 78.233 + 2.45) * 43758.5453) % 1 + 1) % 1;
    const rr = ((Math.sin(idx * 91.173 + 4.89) * 43758.5453) % 1 + 1) % 1;
    const ra = ((Math.sin(idx * 39.425 + 3.67) * 43758.5453) % 1 + 1) % 1;

    // Evenly stratify horizontal positions across the strip while preserving organic scatter
    const bandWidth = 0.88 / count;
    const sx = w * (0.06 + i * bandWidth + rx * bandWidth * 0.85);
    const sy = h * (0.16 + ry * 0.68);
    const coreRadius = 1.05 + rr * 1.15;
    const alpha = 0.56 + ra * 0.44;

    // Subtle soft sparkle halo around brighter micro-stars
    if (rr > 0.55) {
      const haloR = coreRadius * 2.8;
      const halo = ctx.createRadialGradient(sx, sy, 0, sx, sy, haloR);
      halo.addColorStop(0, `rgba(255, 255, 255, ${(alpha * 0.55).toFixed(2)})`);
      halo.addColorStop(0.5, `rgba(232, 214, 255, ${(alpha * 0.20).toFixed(2)})`);
      halo.addColorStop(1, 'rgba(255, 255, 255, 0)');
      ctx.fillStyle = halo;
      ctx.beginPath();
      ctx.arc(sx, sy, haloR, 0, Math.PI * 2);
      ctx.fill();
    }

    ctx.fillStyle = `rgba(255, 255, 255, ${alpha.toFixed(2)})`;
    ctx.beginPath();
    ctx.arc(sx, sy, coreRadius, 0, Math.PI * 2);
    ctx.fill();
  }

  return ctx.getPixelMap(0, 0, w, h);
}

function safeReleasePixelMap(pm: image.PixelMap | null | undefined): void {
  if (pm === null || pm === undefined) {
    return;
  }
  try {
    void pm.release().catch((_err: Object): void => {});
  } catch (_err) {
    // Best-effort native PixelMap release
  }
}

export function releaseAuroraTextureAtlas(): void {
  const atlas = cachedAuroraTextureAtlas;
  cachedAuroraTextureAtlas = null;
  auroraTextureBakeFailed = false;
  if (atlas === null) {
    return;
  }
  safeReleasePixelMap(atlas.deepPrimary);
  safeReleasePixelMap(atlas.deepCrest);
  safeReleasePixelMap(atlas.auroraPrimary);
  safeReleasePixelMap(atlas.auroraCrest);
  safeReleasePixelMap(atlas.auroraSpecular);
  safeReleasePixelMap(atlas.starsLayerA);
  safeReleasePixelMap(atlas.starsLayerB);
}

function getOrBakeAuroraTextureAtlas(): OrbitEffortAuroraTextureAtlas | null {
  if (cachedAuroraTextureAtlas !== null) {
    return cachedAuroraTextureAtlas;
  }
  if (auroraTextureBakeFailed) {
    return null;
  }
  try {
    cachedAuroraTextureAtlas = {
      deepPrimary: bakeAuroraCloudTexture(DEEP_PRIMARY_CLOUD_BLOBS),
      deepCrest: bakeAuroraCloudTexture(DEEP_CREST_CLOUD_BLOBS),
      auroraPrimary: bakeAuroraCloudTexture(AURORA_PRIMARY_CLOUD_BLOBS),
      auroraCrest: bakeAuroraCloudTexture(AURORA_CREST_CLOUD_BLOBS),
      auroraSpecular: bakeAuroraCloudTexture(AURORA_SPECULAR_CLOUD_BLOBS),
      starsLayerA: bakeMicroStarfieldTexture(0, 14),
      starsLayerB: bakeMicroStarfieldTexture(37, 14)
    };
    return cachedAuroraTextureAtlas;
  } catch (_err) {
    auroraTextureBakeFailed = true;
    return null;
  }
}

function applyAuroraSyncSafely(mutate: () => void): void {
  try {
    UIUtils.applySync(mutate);
  } catch (_err) {
    mutate();
  }
}

/**
 * Specular lavender shimmer + counter-phase micro-starfield layers (`XHigh / Max / Ultra`).
 *
 * Isolated into its own `@ComponentV2` so toggling `showHighEnergyLayers` cleanly mounts/unmounts
 * the RenderService animation loops without mutating parent `@Local` state during `onDisAppear()`.
 */
@ComponentV2
struct OrbitEffortHighEnergyField {
  @Param tier: OrbitEffortVisualTier = 'intense';
  @Param trackWidthVp: number = 236;
  @Param reducedMotion: boolean = false;
  @Param atlas: OrbitEffortAuroraTextureAtlas | null = null;

  @Local private shimmerPhase: number = 0;
  @Local private starPhaseA: number = 0;
  @Local private starPhaseB: number = 0;

  private isAttached: boolean = false;
  private loopsRunning: boolean = false;
  private startTimerId: number = -1;

  private clearStartTimer(): void {
    if (this.startTimerId !== -1) {
      clearTimeout(this.startTimerId);
      this.startTimerId = -1;
    }
  }

  aboutToDisappear(): void {
    this.isAttached = false;
    this.loopsRunning = false;
    this.clearStartTimer();
  }

  @Monitor('reducedMotion')
  onReducedMotionChanged(): void {
    if (this.reducedMotion) {
      this.clearStartTimer();
      this.stopLoops();
    } else {
      this.scheduleLoopsStart();
    }
  }

  @Computed
  get starWrapperOpacity(): number {
    if (this.tier === 'intense') {
      return 0.80;
    }
    if (this.tier === 'peak') {
      return 0.92;
    }
    return 1.0;
  }

  private cloudDisplayWidthVp(): number {
    return Math.max(80, this.trackWidthVp * 1.48);
  }

  private cloudDisplayHeightVp(): number {
    return ORBIT_EFFORT_SLIDER_HEIGHT_VP * 1.6;
  }

  private cloudBaseXVp(): number {
    return -(this.cloudDisplayWidthVp() - this.trackWidthVp) * 0.5;
  }

  private cloudBaseYVp(): number {
    return -(this.cloudDisplayHeightVp() - ORBIT_EFFORT_SLIDER_HEIGHT_VP) * 0.5;
  }

  private starDisplayWidthVp(): number {
    return Math.max(80, this.trackWidthVp * 1.12);
  }

  private starDisplayHeightVp(): number {
    return ORBIT_EFFORT_SLIDER_HEIGHT_VP * 1.25;
  }

  private starBaseXVp(): number {
    return -(this.starDisplayWidthVp() - this.trackWidthVp) * 0.5;
  }

  private starBaseYVp(): number {
    return -(this.starDisplayHeightVp() - ORBIT_EFFORT_SLIDER_HEIGHT_VP) * 0.5;
  }

  private stopLoops(): void {
    const wasActive =
      this.loopsRunning ||
      this.shimmerPhase !== 0 ||
      this.starPhaseA !== 0 ||
      this.starPhaseB !== 0;
    this.loopsRunning = false;
    if (!wasActive || !this.isAttached) {
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applyAuroraSyncSafely((): void => {
          this.shimmerPhase = 0;
          this.starPhaseA = 0;
          this.starPhaseB = 0;
        });
      });
    } catch (_err) {
      this.shimmerPhase = 0;
      this.starPhaseA = 0;
      this.starPhaseB = 0;
    }
  }

  private scheduleLoopsStart(): void {
    this.clearStartTimer();
    if (!this.isAttached || this.reducedMotion || this.loopsRunning || this.atlas === null) {
      return;
    }
    this.startTimerId = setTimeout((): void => {
      this.startTimerId = -1;
      this.startLoops();
    }, 16);
  }

  private startLoops(): void {
    if (!this.isAttached || this.reducedMotion || this.loopsRunning || this.atlas === null) {
      return;
    }
    this.loopsRunning = true;
    try {
      const uiCtx: UIContext = this.getUIContext();
      // Coprime specular shimmer (3100 ms) + counter-phase star twinkle (2300 / 1750 ms) in RenderService at 30fps.
      uiCtx.animateTo(
        {
          duration: 3100,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate,
          expectedFrameRateRange: AURORA_EXPECTED_FPS_RANGE
        },
        (): void => {
          applyAuroraSyncSafely((): void => {
            this.shimmerPhase = 1;
          });
        }
      );
      uiCtx.animateTo(
        {
          duration: 2300,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate,
          expectedFrameRateRange: AURORA_EXPECTED_FPS_RANGE
        },
        (): void => {
          applyAuroraSyncSafely((): void => {
            this.starPhaseA = 1;
          });
        }
      );
      uiCtx.animateTo(
        {
          duration: 1750,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate,
          expectedFrameRateRange: AURORA_EXPECTED_FPS_RANGE
        },
        (): void => {
          applyAuroraSyncSafely((): void => {
            this.starPhaseB = 1;
          });
        }
      );
    } catch (_err) {
      this.loopsRunning = false;
    }
  }

  build() {
    if (this.atlas !== null) {
      Stack({ alignContent: Alignment.TopStart }) {
        // Layer 3: Silky lavender/lilac specular liquid shimmer crest
        Image(this.atlas.auroraSpecular)
          .width(this.cloudDisplayWidthVp())
          .height(this.cloudDisplayHeightVp())
          .objectFit(ImageFit.Fill)
          .interpolation(ImageInterpolation.Medium)
          .blendMode(BlendMode.SCREEN, BlendApplyType.FAST)
          .opacity(this.reducedMotion ? 0.68 : (this.shimmerPhase > 0 ? 0.80 : 0.42))
          .translate({
            x: this.reducedMotion
              ? this.cloudBaseXVp()
              : this.cloudBaseXVp() + (this.shimmerPhase > 0 ? 30 : -30),
            y: this.reducedMotion
              ? this.cloudBaseYVp()
              : this.cloudBaseYVp() + (this.shimmerPhase > 0 ? -3 : 3)
          })
          .scale({
            x: this.reducedMotion ? 1.04 : (this.shimmerPhase > 0 ? 1.08 : 1.01),
            y: this.reducedMotion ? 1.06 : (this.shimmerPhase > 0 ? 1.12 : 1.02)
          })
          .draggable(false)
          .hitTestBehavior(HitTestMode.None)

        // Layer 4: Dual counter-phase micro-starfield layers
        Stack({ alignContent: Alignment.TopStart }) {
          Image(this.atlas.starsLayerA)
            .width(this.starDisplayWidthVp())
            .height(this.starDisplayHeightVp())
            .objectFit(ImageFit.Fill)
            .interpolation(ImageInterpolation.Medium)
            .opacity(this.reducedMotion ? 0.84 : (this.starPhaseA > 0 ? 1.0 : 0.28))
            .translate({
              x: this.reducedMotion
                ? this.starBaseXVp()
                : this.starBaseXVp() + (this.starPhaseA > 0 ? 6 : -6),
              y: this.reducedMotion
                ? this.starBaseYVp()
                : this.starBaseYVp() + (this.starPhaseA > 0 ? 1.5 : -1.5)
            })
            .draggable(false)
            .hitTestBehavior(HitTestMode.None)

          Image(this.atlas.starsLayerB)
            .width(this.starDisplayWidthVp())
            .height(this.starDisplayHeightVp())
            .objectFit(ImageFit.Fill)
            .interpolation(ImageInterpolation.Medium)
            .opacity(this.reducedMotion ? 0.72 : (this.starPhaseB > 0 ? 0.24 : 0.98))
            .translate({
              x: this.reducedMotion
                ? this.starBaseXVp()
                : this.starBaseXVp() + (this.starPhaseB > 0 ? -6 : 6),
              y: this.reducedMotion
                ? this.starBaseYVp()
                : this.starBaseYVp() + (this.starPhaseB > 0 ? -1.5 : 1.5)
            })
            .draggable(false)
            .hitTestBehavior(HitTestMode.None)
        }
        .width(this.trackWidthVp)
        .height(ORBIT_EFFORT_SLIDER_HEIGHT_VP)
        .opacity(this.starWrapperOpacity)
        .animation(OrbitTheme.resolveMotion(OrbitTheme.MOTION_UI, this.reducedMotion))
        .hitTestBehavior(HitTestMode.None)
      }
      .width(this.trackWidthVp)
      .height(ORBIT_EFFORT_SLIDER_HEIGHT_VP)
      .hitTestBehavior(HitTestMode.None)
      .onAppear((): void => {
        this.isAttached = true;
        this.scheduleLoopsStart();
      })
      .onDisAppear((): void => {
        this.isAttached = false;
        this.loopsRunning = false;
        this.clearStartTimer();
      })
    }
  }
}

/**
 * Zero-main-thread GPU-composited liquid aurora & micro-starfield layer.
 *
 * Uses one-time process-cached `OffscreenCanvas` `PixelMap` textures animated solely via
 * RenderService-owned infinite `UIContext.animateTo(...)` loops capped at 30fps (`expectedFrameRateRange`).
 * Once started on appear, ArkTS UI thread CPU overhead is 0% (no `FrameCallback`, no per-frame GC).
 * Isolated into its own `@ComponentV2` so 120fps slider drags never re-evaluate or disturb the aurora.
 */
@ComponentV2
struct OrbitEffortAuroraField {
  @Param tier: OrbitEffortVisualTier = 'deep';
  @Param trackWidthVp: number = 236;
  @Param reducedMotion: boolean = false;

  @Local private driftPhaseA: number = 0;
  @Local private driftPhaseB: number = 0;

  private readonly atlas: OrbitEffortAuroraTextureAtlas | null = getOrBakeAuroraTextureAtlas();
  private isFieldAttached: boolean = false;
  private cloudLoopsRunning: boolean = false;
  private cloudStartTimerId: number = -1;

  private clearCloudStartTimer(): void {
    if (this.cloudStartTimerId !== -1) {
      clearTimeout(this.cloudStartTimerId);
      this.cloudStartTimerId = -1;
    }
  }

  aboutToDisappear(): void {
    this.isFieldAttached = false;
    this.cloudLoopsRunning = false;
    this.clearCloudStartTimer();
  }

  @Monitor('reducedMotion')
  onReducedMotionChanged(): void {
    if (this.reducedMotion) {
      this.clearCloudStartTimer();
      this.stopCloudLoops();
    } else {
      this.scheduleCloudLoopsStart();
    }
  }

  @Computed
  get isDeepTier(): boolean {
    return this.tier === 'deep';
  }

  @Computed
  get showHighEnergyLayers(): boolean {
    return effortTierUsesStarfield(this.tier);
  }

  @Computed
  get primaryCloudOpacity(): number {
    if (this.tier === 'deep') {
      return 0.82;
    }
    if (this.tier === 'intense') {
      return 0.90;
    }
    if (this.tier === 'peak') {
      return 0.96;
    }
    return 1.0;
  }

  private cloudDisplayWidthVp(): number {
    return Math.max(80, this.trackWidthVp * 1.48);
  }

  private cloudDisplayHeightVp(): number {
    return ORBIT_EFFORT_SLIDER_HEIGHT_VP * 1.6;
  }

  private cloudBaseXVp(): number {
    return -(this.cloudDisplayWidthVp() - this.trackWidthVp) * 0.5;
  }

  private cloudBaseYVp(): number {
    return -(this.cloudDisplayHeightVp() - ORBIT_EFFORT_SLIDER_HEIGHT_VP) * 0.5;
  }

  private stopCloudLoops(): void {
    const wasActive =
      this.cloudLoopsRunning ||
      this.driftPhaseA !== 0 ||
      this.driftPhaseB !== 0;
    this.cloudLoopsRunning = false;
    if (!wasActive || !this.isFieldAttached) {
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applyAuroraSyncSafely((): void => {
          this.driftPhaseA = 0;
          this.driftPhaseB = 0;
        });
      });
    } catch (_err) {
      this.driftPhaseA = 0;
      this.driftPhaseB = 0;
    }
  }

  private scheduleCloudLoopsStart(): void {
    this.clearCloudStartTimer();
    if (!this.isFieldAttached || this.reducedMotion || this.cloudLoopsRunning || this.atlas === null) {
      return;
    }
    // Single 16ms one-shot defer ensures the initial phase-0 tree is committed to RenderService
    // before attaching infinite GPU compositor animations (never runs again once launched).
    this.cloudStartTimerId = setTimeout((): void => {
      this.cloudStartTimerId = -1;
      this.startCloudLoops();
    }, 16);
  }

  private startCloudLoops(): void {
    if (!this.isFieldAttached || this.reducedMotion || this.cloudLoopsRunning || this.atlas === null) {
      return;
    }
    this.cloudLoopsRunning = true;
    try {
      const uiCtx: UIContext = this.getUIContext();
      // Coprime durations (5200 / 3900 ms) prevent visible repetition while staying locked to 30fps.
      uiCtx.animateTo(
        {
          duration: 5200,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate,
          expectedFrameRateRange: AURORA_EXPECTED_FPS_RANGE
        },
        (): void => {
          applyAuroraSyncSafely((): void => {
            this.driftPhaseA = 1;
          });
        }
      );
      uiCtx.animateTo(
        {
          duration: 3900,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate,
          expectedFrameRateRange: AURORA_EXPECTED_FPS_RANGE
        },
        (): void => {
          applyAuroraSyncSafely((): void => {
            this.driftPhaseB = 1;
          });
        }
      );
    } catch (_err) {
      this.cloudLoopsRunning = false;
    }
  }

  build() {
    if (this.atlas !== null) {
      Stack({ alignContent: Alignment.TopStart }) {
        // Layer 1: Deep cosmic velvet valleys & rich primary plasma body
        Image(this.isDeepTier ? this.atlas.deepPrimary : this.atlas.auroraPrimary)
          .width(this.cloudDisplayWidthVp())
          .height(this.cloudDisplayHeightVp())
          .objectFit(ImageFit.Fill)
          .interpolation(ImageInterpolation.Medium)
          .opacity(this.primaryCloudOpacity)
          .translate({
            x: this.reducedMotion
              ? this.cloudBaseXVp()
              : this.cloudBaseXVp() + (this.driftPhaseA > 0 ? 24 : -24),
            y: this.reducedMotion
              ? this.cloudBaseYVp()
              : this.cloudBaseYVp() + (this.driftPhaseA > 0 ? 4 : -4)
          })
          .scale({
            x: this.reducedMotion ? 1.02 : (this.driftPhaseA > 0 ? 1.07 : 1.0),
            y: this.reducedMotion ? 1.04 : (this.driftPhaseA > 0 ? 1.12 : 1.0)
          })
          .draggable(false)
          .hitTestBehavior(HitTestMode.None)

        // Layer 2: Counter-drifting luminous plasma crest (direct GPU screen blend, no intermediate alpha saveLayer)
        Image(this.isDeepTier ? this.atlas.deepCrest : this.atlas.auroraCrest)
          .width(this.cloudDisplayWidthVp())
          .height(this.cloudDisplayHeightVp())
          .objectFit(ImageFit.Fill)
          .interpolation(ImageInterpolation.Medium)
          .blendMode(BlendMode.SCREEN, BlendApplyType.FAST)
          .opacity(this.reducedMotion ? 0.76 : (this.driftPhaseB > 0 ? 0.86 : 0.56))
          .translate({
            x: this.reducedMotion
              ? this.cloudBaseXVp()
              : this.cloudBaseXVp() + (this.driftPhaseB > 0 ? -26 : 26),
            y: this.reducedMotion
              ? this.cloudBaseYVp()
              : this.cloudBaseYVp() + (this.driftPhaseB > 0 ? -4 : 4)
          })
          .scale({
            x: this.reducedMotion ? 1.02 : (this.driftPhaseB > 0 ? 0.99 : 1.06),
            y: this.reducedMotion ? 1.04 : (this.driftPhaseB > 0 ? 1.0 : 1.10)
          })
          .draggable(false)
          .hitTestBehavior(HitTestMode.None)

        // Layer 3 & 4: Specular lavender crests + counter-phase micro-starfield (only mounted on XHigh / Max / Ultra)
        if (this.showHighEnergyLayers) {
          OrbitEffortHighEnergyField({
            tier: this.tier,
            trackWidthVp: this.trackWidthVp,
            reducedMotion: this.reducedMotion,
            atlas: this.atlas
          })
        }
      }
      .width(this.trackWidthVp)
      .height(ORBIT_EFFORT_SLIDER_HEIGHT_VP)
      .clip(true)
      .hitTestBehavior(HitTestMode.None)
      .onAppear((): void => {
        this.isFieldAttached = true;
        this.scheduleCloudLoopsStart();
      })
      .onDisAppear((): void => {
        this.isFieldAttached = false;
        this.cloudLoopsRunning = false;
        this.clearCloudStartTimer();
      })
    }
  }
}

export function orbitEffortTierVisualSpec(
  effortSlug: string,
  optionIndex: number = 0,
  optionCount: number = 1
): OrbitEffortTierVisualSpec {
  const tier: OrbitEffortVisualTier = resolveEffortVisualTier(effortSlug, optionIndex, optionCount);
  if (tier === 'balanced') {
    return EFFORT_TIER_BALANCED;
  }
  if (tier === 'deep') {
    return EFFORT_TIER_DEEP;
  }
  if (tier === 'intense') {
    return EFFORT_TIER_INTENSE;
  }
  if (tier === 'peak') {
    return EFFORT_TIER_PEAK;
  }
  if (tier === 'aurora') {
    return EFFORT_TIER_AURORA;
  }
  return EFFORT_TIER_QUIET;
}

export function orbitEffortShortLabelResource(
  effort: string,
  fallbackLabel?: string
): ResourceStr {
  const clean = normalizeEffortSliderSlug(effort);
  if (clean === 'off') {
    return $r('app.string.effort_short_off');
  }
  if (clean === 'low') {
    return $r('app.string.effort_short_low');
  }
  if (clean === 'medium') {
    return $r('app.string.effort_short_medium');
  }
  if (clean === 'high') {
    return $r('app.string.effort_short_high');
  }
  if (clean === 'xhigh') {
    return $r('app.string.effort_xhigh_short');
  }
  if (clean === 'max') {
    return $r('app.string.effort_short_max');
  }
  if (clean === 'ultra') {
    return $r('app.string.effort_ultra');
  }
  const source = fallbackLabel !== undefined && fallbackLabel.trim().length > 0
    ? fallbackLabel.trim()
    : effort;
  return formatShortEffortLabel(source);
}

export function orbitEffortFullLabelResource(
  effort: string,
  fallbackLabel?: string
): ResourceStr {
  const clean = normalizeEffortSliderSlug(effort);
  if (clean === 'off') {
    return $r('app.string.effort_off');
  }
  if (clean === 'low') {
    return $r('app.string.effort_low');
  }
  if (clean === 'medium') {
    return $r('app.string.effort_medium');
  }
  if (clean === 'high') {
    return $r('app.string.effort_high');
  }
  if (clean === 'xhigh') {
    return $r('app.string.effort_xhigh');
  }
  if (clean === 'max') {
    return $r('app.string.effort_max');
  }
  if (clean === 'ultra') {
    return $r('app.string.effort_ultra');
  }
  if (fallbackLabel !== undefined && fallbackLabel.trim().length > 0) {
    return fallbackLabel.trim();
  }
  return formatEffortLabel(effort);
}

class OrbitEffortSliderA11yModifier implements AttributeModifier<CommonAttribute> {
  private readonly label: ResourceStr;

  constructor(label: ResourceStr) {
    this.label = label;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    if (typeof this.label === 'string') {
      instance.accessibilityText(this.label);
    } else {
      instance.accessibilityText(this.label);
    }
  }
}

class OrbitEffortButtonA11yModifier implements AttributeModifier<ButtonAttribute> {
  private readonly label: ResourceStr;

  constructor(label: ResourceStr) {
    this.label = label;
  }

  applyNormalAttribute(instance: ButtonAttribute): void {
    if (typeof this.label === 'string') {
      instance.accessibilityText(this.label);
    } else {
      instance.accessibilityText(this.label);
    }
  }
}

function extractGestureLocalX(event: GestureEvent): number | null {
  const infos = event.fingerInfos;
  if (infos !== undefined && infos.length > 0) {
    for (let i = 0; i < infos.length; i++) {
      const f = infos[i];
      if (f !== undefined && Number.isFinite(f.localX)) {
        return f.localX;
      }
    }
  }
  const fingers = event.fingerList;
  if (fingers !== undefined && fingers.length > 0) {
    for (let i = 0; i < fingers.length; i++) {
      const f = fingers[i];
      if (f !== undefined && Number.isFinite(f.localX)) {
        return f.localX;
      }
    }
  }
  return null;
}

/**
 * Orbit Thinking-Effort Slider (`@ComponentV2`) rendered inside `ModelPickerSheet`.
 *
 * Proportions & visual craft inspired directly by Codex Desktop's `PowerSlider`:
 * - Sleek `24vp` pill track (`radius 12vp`) inside a `28vp` frame with a crisp pure-white
 *   `28×28vp` overhanging circular thumb (`1.12x` press lift).
 * - Progressive energy ramp: calm Orbit cool-slate (`Off / Low`) -> crisp Codex Blue (`Medium`)
 *   -> RenderService GPU-composited liquid aurora + twinkling micro-starfield (`High`..`Ultra`)
 *   using process-cached `OffscreenCanvas` `PixelMap` textures and 30fps `expectedFrameRateRange`
 *   property animations (0% ArkTS main-thread per-frame overhead).
 * - Purely local `@Local` preview state during 120fps drag; commits once on lift or tap.
 */
@ComponentV2
export struct OrbitEffortSlider {
  @Param sliderOptions: ThinkingOptionSpecDto[] = [];
  @Param activeEffortSlug: string = '';
  @Param reducedMotion: boolean = false;
  @Event onCommitEffort: (effort: string) => void = (_effort: string): void => {};
  @Event onTriggerHaptic: (preset: OrbitHapticPreset) => void = (_preset: OrbitHapticPreset): void => {};

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private trackWidthVp: number = 236;
  @Local private isDragging: boolean = false;
  @Local private dragFraction: number = 0;
  @Local private previewStopIndex: number = -1;

  private panStartLocalXVp: number = 0;

  @Computed
  get committedStopIndex(): number {
    return findEffortOptionIndex(this.sliderOptions, this.activeEffortSlug);
  }

  @Computed
  get displayedStopIndex(): number {
    const count = this.sliderOptions.length;
    if (count <= 0) {
      return -1;
    }
    if (this.previewStopIndex >= 0 && this.previewStopIndex < count) {
      return this.previewStopIndex;
    }
    return Math.max(0, Math.min(count - 1, this.committedStopIndex));
  }

  @Computed
  get activeFraction(): number {
    const count = this.sliderOptions.length;
    if (count <= 1) {
      return 0;
    }
    if (this.isDragging) {
      return this.dragFraction;
    }
    return effortIndexToFraction(this.displayedStopIndex, count);
  }

  @Computed
  get activeOption(): ThinkingOptionSpecDto | null {
    const idx = this.displayedStopIndex;
    if (idx < 0 || idx >= this.sliderOptions.length) {
      return null;
    }
    return this.sliderOptions[idx];
  }

  @Computed
  get activeSlug(): string {
    const opt = this.activeOption;
    if (opt !== null) {
      return normalizeEffortSliderSlug(opt.effort);
    }
    return normalizeEffortSliderSlug(this.activeEffortSlug);
  }

  @Computed
  get activeVisual(): OrbitEffortTierVisualSpec {
    return orbitEffortTierVisualSpec(
      this.activeSlug,
      Math.max(0, this.displayedStopIndex),
      Math.max(1, this.sliderOptions.length)
    );
  }

  @Computed
  get thumbCenterXVp(): number {
    return resolveEffortThumbCenterXVp(
      this.activeFraction,
      this.trackWidthVp,
      ORBIT_EFFORT_TRACK_INSET_VP
    );
  }

  @Computed
  get fillWidthVp(): number {
    return resolveEffortFillWidthVp(
      this.activeFraction,
      this.trackWidthVp,
      ORBIT_EFFORT_THUMB_WIDTH_VP,
      ORBIT_EFFORT_TRACK_INSET_VP
    );
  }

  @Computed
  get motionParam(): AnimateParam {
    if (this.isDragging || this.reducedMotion) {
      return OrbitTheme.MOTION_ZERO;
    }
    return OrbitTheme.MOTION_UI;
  }

  private stopCenterXVp(stopIdx: number): number {
    const count = this.sliderOptions.length;
    const stopFrac = effortIndexToFraction(stopIdx, count);
    return resolveEffortThumbCenterXVp(stopFrac, this.trackWidthVp, ORBIT_EFFORT_TRACK_INSET_VP);
  }

  private isStopPassed(stopIdx: number): boolean {
    return stopIdx <= this.displayedStopIndex;
  }

  private isStopActive(stopIdx: number): boolean {
    return stopIdx === this.displayedStopIndex;
  }

  private isStopCovered(stopIdx: number): boolean {
    return isEffortStopCoveredByThumb(
      stopIdx,
      this.sliderOptions.length,
      this.activeFraction,
      this.trackWidthVp,
      ORBIT_EFFORT_THUMB_WIDTH_VP,
      ORBIT_EFFORT_TRACK_INSET_VP
    );
  }

  private stopCaptionSlotWidthVp(): number {
    const count = Math.max(1, this.sliderOptions.length);
    return Math.max(36, Math.floor(this.trackWidthVp / count));
  }

  private stopCaptionTranslateXVp(stopIdx: number): number {
    const count = this.sliderOptions.length;
    const slotW = this.stopCaptionSlotWidthVp();
    if (count <= 1 || stopIdx <= 0) {
      return 0;
    }
    if (stopIdx >= count - 1) {
      return Math.max(0, this.trackWidthVp - slotW);
    }
    const rawX = this.stopCenterXVp(stopIdx) - slotW / 2;
    return Math.max(0, Math.min(Math.max(0, this.trackWidthVp - slotW), rawX));
  }

  private stopCaptionTextAlign(stopIdx: number): TextAlign {
    const count = this.sliderOptions.length;
    if (stopIdx <= 0) {
      return TextAlign.Start;
    }
    if (stopIdx >= count - 1) {
      return TextAlign.End;
    }
    return TextAlign.Center;
  }

  private fireStepHaptic(stopIdx: number): void {
    const opts = this.sliderOptions;
    if (stopIdx < 0 || stopIdx >= opts.length) {
      return;
    }
    const isPeak = isPeakHapticEffortStop(opts[stopIdx].effort, stopIdx, opts.length);
    this.onTriggerHaptic(isPeak ? 'sharp' : 'tick');
  }

  private commitStopByIndex(targetIdx: number): void {
    const opts = this.sliderOptions;
    if (targetIdx < 0 || targetIdx >= opts.length) {
      return;
    }
    const targetEffort = opts[targetIdx].effort;
    const currentSlug = normalizeEffortSliderSlug(this.activeEffortSlug);
    const targetSlug = normalizeEffortSliderSlug(targetEffort);
    if (targetSlug !== currentSlug) {
      if (isPeakHapticEffortStop(targetEffort, targetIdx, opts.length)) {
        this.onTriggerHaptic('sharp');
      }
      this.onCommitEffort(targetEffort);
    } else {
      this.onTriggerHaptic('selection');
    }
  }

  private handlePanStart(event: GestureEvent): void {
    if (this.sliderOptions.length <= 1) {
      return;
    }
    const localX = extractGestureLocalX(event);
    const fallbackX = resolveEffortThumbCenterXVp(
      effortIndexToFraction(Math.max(0, this.committedStopIndex), this.sliderOptions.length),
      this.trackWidthVp,
      ORBIT_EFFORT_TRACK_INSET_VP
    );
    const startX = localX !== null ? localX : fallbackX;
    this.panStartLocalXVp = startX;
    const nextFrac = trackLocalXToEffortFraction(startX, this.trackWidthVp, ORBIT_EFFORT_TRACK_INSET_VP);
    const nextIdx = fractionToNearestEffortIndex(nextFrac, this.sliderOptions.length);
    const prevIdx = Math.max(0, this.committedStopIndex);
    this.isDragging = true;
    this.dragFraction = nextFrac;
    this.previewStopIndex = nextIdx;
    if (nextIdx >= 0 && nextIdx < this.sliderOptions.length) {
      if (nextIdx !== prevIdx) {
        this.fireStepHaptic(nextIdx);
      } else {
        this.onTriggerHaptic('selection');
      }
    }
  }

  private handlePanUpdate(event: GestureEvent): void {
    if (!this.isDragging || this.sliderOptions.length <= 1) {
      return;
    }
    const currentX = this.panStartLocalXVp + event.offsetX;
    const nextFrac = trackLocalXToEffortFraction(currentX, this.trackWidthVp, ORBIT_EFFORT_TRACK_INSET_VP);
    const nextIdx = fractionToNearestEffortIndex(nextFrac, this.sliderOptions.length);
    this.dragFraction = nextFrac;
    if (nextIdx !== this.previewStopIndex && nextIdx >= 0 && nextIdx < this.sliderOptions.length) {
      this.previewStopIndex = nextIdx;
      this.fireStepHaptic(nextIdx);
    }
  }

  private handlePanEnd(): void {
    if (!this.isDragging) {
      return;
    }
    const opts = this.sliderOptions;
    const finalIdx =
      this.previewStopIndex >= 0 && this.previewStopIndex < opts.length
        ? this.previewStopIndex
        : Math.max(0, this.committedStopIndex);
    this.isDragging = false;
    this.dragFraction = effortIndexToFraction(finalIdx, opts.length);
    this.previewStopIndex = -1;
    if (finalIdx >= 0 && finalIdx < opts.length) {
      const targetEffort = opts[finalIdx].effort;
      if (normalizeEffortSliderSlug(targetEffort) !== normalizeEffortSliderSlug(this.activeEffortSlug)) {
        this.onCommitEffort(targetEffort);
      }
    }
  }

  private handlePanCancel(): void {
    if (!this.isDragging) {
      return;
    }
    const baseIdx = Math.max(0, this.committedStopIndex);
    this.isDragging = false;
    this.previewStopIndex = -1;
    this.dragFraction = effortIndexToFraction(baseIdx, this.sliderOptions.length);
  }

  private handleTrackTap(event: GestureEvent): void {
    if (this.sliderOptions.length <= 1) {
      return;
    }
    const localX = extractGestureLocalX(event);
    if (localX === null) {
      return;
    }
    const frac = trackLocalXToEffortFraction(localX, this.trackWidthVp, ORBIT_EFFORT_TRACK_INSET_VP);
    const targetIdx = fractionToNearestEffortIndex(frac, this.sliderOptions.length);
    this.commitStopByIndex(targetIdx);
  }

  private sliderA11yLabel(): ResourceStr {
    const opt = this.activeOption;
    const labelText = opt !== null && opt.label.trim().length > 0
      ? opt.label.trim()
      : formatEffortLabel(this.activeEffortSlug);
    return $r('app.string.a11y_effort_slider', labelText);
  }

  build() {
    Column({ space: 6 }) {
      Row() {
        Text($r('app.string.model_picker_thinking'))
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })
      .alignItems(VerticalAlign.Center)

      // Codex-proportioned 28vp Slider Root (24vp pill track + 28vp overhanging pure-white circle thumb)
      Stack({ alignContent: Alignment.Start }) {
        // Clipped 24vp Pill Track Container
        Stack({ alignContent: Alignment.Start }) {
          // Active Fill Clipping Curtain (smoothly reveals anchored living aurora field)
          Stack({ alignContent: Alignment.TopStart }) {
            // Instant dual-mode gradient base (Low slate / Med Codex blue / High..Ultra base)
            Row()
              .width(this.trackWidthVp)
              .height(ORBIT_EFFORT_SLIDER_HEIGHT_VP)
              .linearGradient({
                angle: 90,
                colors: this.activeVisual.fillStops
              })

            // Zero-JS RenderService GPU-composited Liquid Aurora + Micro-Starfield (only mounted on High..Ultra)
            if (this.activeVisual.usesAuroraField) {
              OrbitEffortAuroraField({
                tier: this.activeVisual.tier,
                trackWidthVp: this.trackWidthVp,
                reducedMotion: this.reducedMotion || this.store.isAppInBackground
              })
            }

            // Delicate top glass rim highlight inside the filled pill
            Row()
              .width('100%')
              .height(10)
              .linearGradient({
                angle: 180,
                colors: EFFORT_SHEEN_STOPS
              })
          }
          .width(this.fillWidthVp)
          .height(ORBIT_EFFORT_SLIDER_HEIGHT_VP)
          .borderRadius(ORBIT_EFFORT_SLIDER_HEIGHT_VP / 2)
          .clip(true)
          .animation(this.motionParam)
          .hitTestBehavior(HitTestMode.None)

          // Discrete 4vp Stop Detent Ticks (translucent white over filled pill, neutral on empty track)
          Repeat<ThinkingOptionSpecDto>(this.sliderOptions)
            .each((ri: RepeatItem<ThinkingOptionSpecDto>) => {
              Row()
                .width(4)
                .height(4)
                .borderRadius(2)
                .backgroundColor(
                  this.isStopPassed(ri.index)
                    ? $r('app.color.orbit_effort_tick_active')
                    : $r('app.color.orbit_effort_tick_inactive')
                )
                .opacity(this.isStopCovered(ri.index) ? 0 : 1)
                .translate({ x: this.stopCenterXVp(ri.index) - 2 })
                .animation(OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.reducedMotion))
                .hitTestBehavior(HitTestMode.None)
            })
            .key((opt: ThinkingOptionSpecDto, idx: number): string => `effort_tick_${opt.effort}_${idx}`)
        }
        .width('100%')
        .height(ORBIT_EFFORT_SLIDER_HEIGHT_VP)
        .borderRadius(ORBIT_EFFORT_SLIDER_HEIGHT_VP / 2)
        .backgroundColor($r('app.color.orbit_effort_track_bg'))
        .border({
          width: OrbitTokens.HAIRLINE,
          color: $r('app.color.orbit_effort_track_border')
        })
        .clip(true)
        .hitTestBehavior(HitTestMode.None)

        // Overhanging 28x28vp Pure-White Circular Thumb (scales to 1.12x on drag like Codex Desktop)
        Row()
          .width(ORBIT_EFFORT_THUMB_WIDTH_VP)
          .height(ORBIT_EFFORT_THUMB_HEIGHT_VP)
          .borderRadius(ORBIT_EFFORT_THUMB_WIDTH_VP / 2)
          .backgroundColor($r('app.color.orbit_effort_thumb_bg'))
          .border({
            width: OrbitTokens.HAIRLINE,
            color: $r('app.color.orbit_effort_thumb_border')
          })
          .shadow({
            radius: OrbitTheme.shadowPx(this.isDragging ? 10 : 5),
            color: $r('app.color.orbit_effort_thumb_shadow'),
            offsetX: 0,
            offsetY: OrbitTheme.shadowPx(this.isDragging ? 2 : 1)
          })
          .scale({
            x: this.isDragging ? 1.12 : 1,
            y: this.isDragging ? 1.12 : 1
          })
          .translate({ x: this.thumbCenterXVp - ORBIT_EFFORT_THUMB_WIDTH_VP / 2 })
          .animation(this.motionParam)
          .hitTestBehavior(HitTestMode.None)
      }
      .width('100%')
      .height(ORBIT_EFFORT_SLIDER_ROOT_HEIGHT_VP)
      .responseRegion({ x: 0, y: -8, width: '100%', height: 44 })
      .accessibilityRole(AccessibilityRoleType.SLIDER)
      .attributeModifier(new OrbitEffortSliderA11yModifier(this.sliderA11yLabel()))
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        const w = Number(newArea.width);
        if (Number.isFinite(w) && w > 0 && Math.abs(w - this.trackWidthVp) >= 0.5) {
          this.trackWidthVp = w;
        }
      })
      .gesture(
        GestureGroup(
          GestureMode.Exclusive,
          PanGesture({ direction: PanDirection.Horizontal, distance: 4 })
            .onActionStart((event: GestureEvent): void => {
              this.handlePanStart(event);
            })
            .onActionUpdate((event: GestureEvent): void => {
              this.handlePanUpdate(event);
            })
            .onActionEnd((_event: GestureEvent): void => {
              this.handlePanEnd();
            })
            .onActionCancel((): void => {
              this.handlePanCancel();
            }),
          TapGesture({ count: 1 })
            .onAction((event: GestureEvent): void => {
              this.handleTrackTap(event);
            })
        )
      )

      // Direct-tap stop caption scale geometrically aligned beneath every tick stop
      if (this.sliderOptions.length > 1) {
        Stack({ alignContent: Alignment.Start }) {
          Repeat<ThinkingOptionSpecDto>(this.sliderOptions)
            .each((ri: RepeatItem<ThinkingOptionSpecDto>) => {
              Button({ type: ButtonType.Normal, stateEffect: false }) {
                Text(orbitEffortShortLabelResource(ri.item.effort, ri.item.label))
                  .fontSize(11)
                  .fontWeight(this.isStopActive(ri.index) ? FontWeight.Medium : FontWeight.Normal)
                  .fontColor(
                    this.isStopActive(ri.index)
                      ? this.activeVisual.fgColor
                      : ORBIT_COLOR.fgMuted
                  )
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .textAlign(this.stopCaptionTextAlign(ri.index))
                  .width('100%')
              }
              .width(this.stopCaptionSlotWidthVp())
              .constraintSize({ minHeight: 20 })
              .padding({
                left: ri.index === 0 ? OrbitTokens.SPACE_XS : 2,
                right: ri.index === this.sliderOptions.length - 1 ? OrbitTokens.SPACE_XS : 2,
                top: 1,
                bottom: 1
              })
              .translate({ x: this.stopCaptionTranslateXVp(ri.index) })
              .backgroundColor(Color.Transparent)
              .attributeModifier(
                new OrbitEffortButtonA11yModifier(
                  orbitEffortFullLabelResource(ri.item.effort, ri.item.label)
                )
              )
              .accessibilitySelected(this.isStopActive(ri.index))
              .onClick((): void => {
                this.commitStopByIndex(ri.index);
              })
            })
            .key((opt: ThinkingOptionSpecDto, idx: number): string => `effort_lbl_${opt.effort}_${idx}`)
        }
        .width('100%')
        .constraintSize({ minHeight: 20 })
      }
    }
    .width('100%')
  }
}
