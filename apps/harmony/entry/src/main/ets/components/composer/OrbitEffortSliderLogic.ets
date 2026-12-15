import { ThinkingOptionSpecDto } from '../../model/OrbitTypes';

/**
 * Pure geometry, tier-mapping, and snapping helpers for `OrbitEffortSlider` inside
 * `ModelPickerSheet`.
 *
 * Kept UI-free so `ohosTest` unit suites can verify every stop mapping, drag clamping,
 * and tick coverage rule deterministically.
 */

export const ORBIT_EFFORT_SLIDER_ROOT_HEIGHT_VP: number = 28;
export const ORBIT_EFFORT_SLIDER_HEIGHT_VP: number = 24;
export const ORBIT_EFFORT_THUMB_WIDTH_VP: number = 28;
export const ORBIT_EFFORT_THUMB_HEIGHT_VP: number = 28;
export const ORBIT_EFFORT_TRACK_INSET_VP: number = 14;
export const ORBIT_EFFORT_AURORA_MIN_FPS: number = 15;
export const ORBIT_EFFORT_AURORA_EXPECTED_FPS: number = 30;
export const ORBIT_EFFORT_AURORA_MAX_FPS: number = 30;

export type OrbitEffortVisualTier =
  | 'quiet'
  | 'balanced'
  | 'deep'
  | 'intense'
  | 'peak'
  | 'aurora';

export function effortTierUsesAuroraField(tier: OrbitEffortVisualTier): boolean {
  return tier === 'deep' || tier === 'intense' || tier === 'peak' || tier === 'aurora';
}

export function effortTierUsesStarfield(tier: OrbitEffortVisualTier): boolean {
  return tier === 'intense' || tier === 'peak' || tier === 'aurora';
}

export function normalizeEffortSliderSlug(raw: string): string {
  const clean = raw.trim().toLowerCase();
  if (clean === 'extra_high' || clean === 'extra-high' || clean === 'extra high') {
    return 'xhigh';
  }
  if (clean === 'none' || clean === 'disabled') {
    return 'off';
  }
  if (clean === 'minimal') {
    return 'low';
  }
  if (clean === 'med') {
    return 'medium';
  }
  if (clean === 'ultracode') {
    return 'ultra';
  }
  return clean;
}

/**
 * Maps an effort slug onto Orbit's 6-tier "Orbital Quiet Precision + High-Tier Bloom" spectrum:
 * - `off` / `low`   -> `quiet`    (cool slate monochrome, calm at rest)
 * - `medium`        -> `balanced` (whisper frost-blue slate)
 * - `high`          -> `deep`     (focused cobalt-indigo)
 * - `xhigh`         -> `intense`  (indigo -> amethyst violet)
 * - `max`           -> `peak`     (rich orchid violet)
 * - `ultra`         -> `aurora`   (luminous aurora indigo -> violet -> rose)
 *
 * Unknown/custom provider slugs fall back gracefully to their normalized stop index.
 */
export function resolveEffortVisualTier(
  effortSlug: string,
  optionIndex: number = 0,
  optionCount: number = 1
): OrbitEffortVisualTier {
  const slug = normalizeEffortSliderSlug(effortSlug);
  if (slug === 'off' || slug === 'low') {
    return 'quiet';
  }
  if (slug === 'medium') {
    return 'balanced';
  }
  if (slug === 'high') {
    return 'deep';
  }
  if (slug === 'xhigh') {
    return 'intense';
  }
  if (slug === 'max') {
    return 'peak';
  }
  if (slug === 'ultra') {
    return 'aurora';
  }
  if (optionCount <= 1) {
    return 'quiet';
  }
  const frac = effortIndexToFraction(optionIndex, optionCount);
  if (frac <= 0.15) {
    return 'quiet';
  }
  if (frac <= 0.35) {
    return 'balanced';
  }
  if (frac <= 0.55) {
    return 'deep';
  }
  if (frac <= 0.75) {
    return 'intense';
  }
  if (frac < 0.95) {
    return 'peak';
  }
  return 'aurora';
}

export function isHighIntensityEffortTier(tier: OrbitEffortVisualTier): boolean {
  return tier === 'intense' || tier === 'peak' || tier === 'aurora';
}

export function isAuroraUltraEffort(effortSlug: string): boolean {
  return normalizeEffortSliderSlug(effortSlug) === 'ultra';
}

export function isPeakHapticEffortStop(
  effortSlug: string,
  stopIndex: number,
  optionCount: number
): boolean {
  const slug = normalizeEffortSliderSlug(effortSlug);
  if (slug === 'max' || slug === 'ultra') {
    return true;
  }
  return optionCount >= 4 && stopIndex === optionCount - 1;
}

export function findEffortOptionIndex(
  options: ThinkingOptionSpecDto[],
  activeSlug: string
): number {
  if (options.length === 0) {
    return -1;
  }
  const target = normalizeEffortSliderSlug(activeSlug);
  if (target.length > 0) {
    for (let i = 0; i < options.length; i++) {
      if (normalizeEffortSliderSlug(options[i].effort) === target) {
        return i;
      }
    }
  }
  for (let i = 0; i < options.length; i++) {
    if (options[i].is_default) {
      return i;
    }
  }
  return 0;
}

export function clampEffortFraction(raw: number): number {
  if (!Number.isFinite(raw)) {
    return 0;
  }
  if (raw <= 0) {
    return 0;
  }
  if (raw >= 1) {
    return 1;
  }
  return raw;
}

export function effortIndexToFraction(index: number, optionCount: number): number {
  if (optionCount <= 1) {
    return 0;
  }
  const clamped = Math.max(0, Math.min(optionCount - 1, Math.round(index)));
  return clamped / (optionCount - 1);
}

export function fractionToNearestEffortIndex(fraction: number, optionCount: number): number {
  if (optionCount <= 0) {
    return -1;
  }
  if (optionCount === 1) {
    return 0;
  }
  const clamped = clampEffortFraction(fraction);
  return Math.max(0, Math.min(optionCount - 1, Math.round(clamped * (optionCount - 1))));
}

export function trackLocalXToEffortFraction(
  localXVp: number,
  trackWidthVp: number,
  insetVp: number = ORBIT_EFFORT_TRACK_INSET_VP
): number {
  if (!Number.isFinite(localXVp) || !Number.isFinite(trackWidthVp) || trackWidthVp <= 0) {
    return 0;
  }
  const safeInset = Math.max(0, Math.min(insetVp, trackWidthVp * 0.45));
  const usable = trackWidthVp - safeInset * 2;
  if (usable <= 0.5) {
    return localXVp >= trackWidthVp * 0.5 ? 1 : 0;
  }
  return clampEffortFraction((localXVp - safeInset) / usable);
}

export function resolveEffortThumbCenterXVp(
  fraction: number,
  trackWidthVp: number,
  insetVp: number = ORBIT_EFFORT_TRACK_INSET_VP
): number {
  if (!Number.isFinite(trackWidthVp) || trackWidthVp <= 0) {
    return insetVp;
  }
  const safeInset = Math.max(0, Math.min(insetVp, trackWidthVp * 0.45));
  const usable = Math.max(0, trackWidthVp - safeInset * 2);
  return safeInset + clampEffortFraction(fraction) * usable;
}

/**
 * Computes the luminous filled track width so the active spectrum smoothly wraps around the
 * thumb from the left track edge to the right edge of the thumb pill (+ small optical margin).
 */
export function resolveEffortFillWidthVp(
  fraction: number,
  trackWidthVp: number,
  thumbWidthVp: number = ORBIT_EFFORT_THUMB_WIDTH_VP,
  insetVp: number = ORBIT_EFFORT_TRACK_INSET_VP
): number {
  if (!Number.isFinite(trackWidthVp) || trackWidthVp <= 0) {
    return 0;
  }
  const centerX = resolveEffortThumbCenterXVp(fraction, trackWidthVp, insetVp);
  const rawWidth = centerX + Math.round(thumbWidthVp * 0.5) - 2;
  return Math.max(ORBIT_EFFORT_SLIDER_HEIGHT_VP, Math.min(trackWidthVp, rawWidth));
}

export function isEffortStopCoveredByThumb(
  stopIndex: number,
  optionCount: number,
  currentFraction: number,
  trackWidthVp: number,
  thumbWidthVp: number = ORBIT_EFFORT_THUMB_WIDTH_VP,
  insetVp: number = ORBIT_EFFORT_TRACK_INSET_VP
): boolean {
  if (optionCount <= 1 || !Number.isFinite(trackWidthVp) || trackWidthVp <= 0) {
    return true;
  }
  const stopX = resolveEffortThumbCenterXVp(
    effortIndexToFraction(stopIndex, optionCount),
    trackWidthVp,
    insetVp
  );
  const thumbX = resolveEffortThumbCenterXVp(currentFraction, trackWidthVp, insetVp);
  return Math.abs(stopX - thumbX) < thumbWidthVp * 0.56;
}

export interface OrbitEffortCaptionBounds {
  translateXVp: number;
  widthVp: number;
}

/**
 * Allocates strictly non-overlapping caption hit cells partitioned at midpoints between adjacent
 * stop centers so 2–6 stops never overlap at narrow popover widths (e.g. 204vp / 236vp).
 */
export function resolveEffortCaptionBounds(
  stopIndex: number,
  optionCount: number,
  trackWidthVp: number,
  insetVp: number = ORBIT_EFFORT_TRACK_INSET_VP
): OrbitEffortCaptionBounds {
  if (!Number.isFinite(trackWidthVp) || trackWidthVp <= 0) {
    return { translateXVp: 0, widthVp: 0 };
  }
  if (optionCount <= 1) {
    return { translateXVp: 0, widthVp: trackWidthVp };
  }
  const idx = Math.max(0, Math.min(optionCount - 1, Math.round(stopIndex)));
  const centerX = resolveEffortThumbCenterXVp(
    effortIndexToFraction(idx, optionCount),
    trackWidthVp,
    insetVp
  );
  const leftX = idx <= 0
    ? 0
    : (resolveEffortThumbCenterXVp(effortIndexToFraction(idx - 1, optionCount), trackWidthVp, insetVp) + centerX) * 0.5;
  const rightX = idx >= optionCount - 1
    ? trackWidthVp
    : (centerX + resolveEffortThumbCenterXVp(effortIndexToFraction(idx + 1, optionCount), trackWidthVp, insetVp)) * 0.5;
  return {
    translateXVp: leftX,
    widthVp: Math.max(0, rightX - leftX)
  };
}
