import { describe, expect, it } from '@ohos/hypium';
import {
  ORBIT_EFFORT_AURORA_EXPECTED_FPS,
  ORBIT_EFFORT_AURORA_MAX_FPS,
  ORBIT_EFFORT_AURORA_MIN_FPS,
  ORBIT_EFFORT_TRACK_INSET_VP,
  clampEffortFraction,
  effortIndexToFraction,
  effortTierUsesAuroraField,
  effortTierUsesStarfield,
  findEffortOptionIndex,
  fractionToNearestEffortIndex,
  isAuroraUltraEffort,
  isEffortStopCoveredByThumb,
  isHighIntensityEffortTier,
  isPeakHapticEffortStop,
  normalizeEffortSliderSlug,
  resolveEffortCaptionBounds,
  resolveEffortFillWidthVp,
  resolveEffortThumbCenterXVp,
  resolveEffortVisualTier,
  trackLocalXToEffortFraction
} from '../../../main/ets/components/composer/OrbitEffortSliderLogic';
import {
  OrbitNativeHapticDriver,
  normalizeOrbitHapticPreset,
  resolveNativeHapticEffectId,
  triggerNativeHapticWithDriver
} from '../../../main/ets/model/OrbitDeviceBridge';
import { ThinkingOptionSpecDto } from '../../../main/ets/model/OrbitTypes';

function makeOption(effort: string, label: string, isDefault: boolean = false): ThinkingOptionSpecDto {
  return {
    effort: effort,
    label: label,
    description: null,
    is_default: isDefault
  };
}

export default function orbitEffortSliderTest(): void {
  describe('OrbitEffortSliderLogic', () => {
    it('normalizes aliases and maps all six progressive visual tiers accurately', 0, () => {
      expect(normalizeEffortSliderSlug(' EXTRA_HIGH ')).assertEqual('xhigh');
      expect(normalizeEffortSliderSlug('extra-high')).assertEqual('xhigh');
      expect(normalizeEffortSliderSlug('none')).assertEqual('off');
      expect(normalizeEffortSliderSlug('minimal')).assertEqual('low');
      expect(normalizeEffortSliderSlug('med')).assertEqual('medium');
      expect(normalizeEffortSliderSlug('ultracode')).assertEqual('ultra');

      expect(resolveEffortVisualTier('off')).assertEqual('quiet');
      expect(resolveEffortVisualTier('low')).assertEqual('quiet');
      expect(resolveEffortVisualTier('medium')).assertEqual('balanced');
      expect(resolveEffortVisualTier('high')).assertEqual('deep');
      expect(resolveEffortVisualTier('xhigh')).assertEqual('intense');
      expect(resolveEffortVisualTier('extra_high')).assertEqual('intense');
      expect(resolveEffortVisualTier('max')).assertEqual('peak');
      expect(resolveEffortVisualTier('ultra')).assertEqual('aurora');

      // Unknown custom provider slugs fall back cleanly across normalized position
      expect(resolveEffortVisualTier('custom_a', 0, 5)).assertEqual('quiet');
      expect(resolveEffortVisualTier('custom_b', 1, 5)).assertEqual('balanced');
      expect(resolveEffortVisualTier('custom_c', 2, 5)).assertEqual('deep');
      expect(resolveEffortVisualTier('custom_d', 3, 5)).assertEqual('intense');
      expect(resolveEffortVisualTier('custom_e', 4, 5)).assertEqual('aurora');

      expect(isHighIntensityEffortTier('quiet')).assertFalse();
      expect(isHighIntensityEffortTier('balanced')).assertFalse();
      expect(isHighIntensityEffortTier('deep')).assertFalse();
      expect(isHighIntensityEffortTier('intense')).assertTrue();
      expect(isHighIntensityEffortTier('peak')).assertTrue();
      expect(isHighIntensityEffortTier('aurora')).assertTrue();
      expect(isAuroraUltraEffort('ultra')).assertTrue();
      expect(isAuroraUltraEffort('max')).assertFalse();

      // Zero-JS GPU aurora & starfield layer gating + 30fps compositor cap
      expect(effortTierUsesAuroraField('quiet')).assertFalse();
      expect(effortTierUsesAuroraField('balanced')).assertFalse();
      expect(effortTierUsesAuroraField('deep')).assertTrue();
      expect(effortTierUsesAuroraField('intense')).assertTrue();
      expect(effortTierUsesAuroraField('peak')).assertTrue();
      expect(effortTierUsesAuroraField('aurora')).assertTrue();
      expect(effortTierUsesStarfield('quiet')).assertFalse();
      expect(effortTierUsesStarfield('balanced')).assertFalse();
      expect(effortTierUsesStarfield('deep')).assertFalse();
      expect(effortTierUsesStarfield('intense')).assertTrue();
      expect(effortTierUsesStarfield('peak')).assertTrue();
      expect(effortTierUsesStarfield('aurora')).assertTrue();
      expect(ORBIT_EFFORT_AURORA_MIN_FPS).assertEqual(15);
      expect(ORBIT_EFFORT_AURORA_EXPECTED_FPS).assertEqual(30);
      expect(ORBIT_EFFORT_AURORA_MAX_FPS).assertEqual(30);

      expect(isPeakHapticEffortStop('low', 0, 6)).assertFalse();
      expect(isPeakHapticEffortStop('high', 2, 6)).assertFalse();
      expect(isPeakHapticEffortStop('max', 4, 6)).assertTrue();
      expect(isPeakHapticEffortStop('ultra', 5, 6)).assertTrue();
      expect(isPeakHapticEffortStop('xhigh', 3, 4)).assertTrue();
    });

    it('maps Codex 6-stop coordinates, clamping, snapping, and fill geometry accurately', 0, () => {
      const codexOptions: ThinkingOptionSpecDto[] = [
        makeOption('low', 'Low', true),
        makeOption('medium', 'Medium'),
        makeOption('high', 'High'),
        makeOption('xhigh', 'Extra High'),
        makeOption('max', 'Max'),
        makeOption('ultra', 'Ultra')
      ];

      expect(findEffortOptionIndex(codexOptions, 'extra_high')).assertEqual(3);
      expect(findEffortOptionIndex(codexOptions, 'unknown')).assertEqual(0);
      expect(findEffortOptionIndex([], 'high')).assertEqual(-1);

      expect(clampEffortFraction(-0.5)).assertEqual(0);
      expect(clampEffortFraction(1.5)).assertEqual(1);
      expect(clampEffortFraction(Number.NaN)).assertEqual(0);

      expect(effortIndexToFraction(0, 6)).assertEqual(0);
      expect(effortIndexToFraction(5, 6)).assertEqual(1);
      expect(effortIndexToFraction(0, 1)).assertEqual(0);

      expect(fractionToNearestEffortIndex(0, 6)).assertEqual(0);
      expect(fractionToNearestEffortIndex(0.2, 6)).assertEqual(1);
      expect(fractionToNearestEffortIndex(0.6, 6)).assertEqual(3);
      expect(fractionToNearestEffortIndex(1, 6)).assertEqual(5);
      expect(fractionToNearestEffortIndex(0.5, 0)).assertEqual(-1);

      // Track width 236vp, inset 14vp -> usable span 208vp
      const widthVp = 236;
      expect(trackLocalXToEffortFraction(0, widthVp, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(0);
      expect(trackLocalXToEffortFraction(14, widthVp, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(0);
      expect(trackLocalXToEffortFraction(118, widthVp, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(0.5);
      expect(trackLocalXToEffortFraction(222, widthVp, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(1);
      expect(trackLocalXToEffortFraction(300, widthVp, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(1);
      expect(trackLocalXToEffortFraction(40, 0, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(0);

      expect(resolveEffortThumbCenterXVp(0, widthVp, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(14);
      expect(resolveEffortThumbCenterXVp(0.5, widthVp, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(118);
      expect(resolveEffortThumbCenterXVp(1, widthVp, ORBIT_EFFORT_TRACK_INSET_VP)).assertEqual(222);

      const minFill = resolveEffortFillWidthVp(0, widthVp);
      const midFill = resolveEffortFillWidthVp(0.5, widthVp);
      const maxFill = resolveEffortFillWidthVp(1, widthVp);
      expect(minFill >= 24 && minFill < midFill).assertTrue();
      expect(midFill < maxFill && maxFill <= widthVp).assertTrue();

      expect(isEffortStopCoveredByThumb(0, 6, 0, widthVp)).assertTrue();
      expect(isEffortStopCoveredByThumb(5, 6, 0, widthVp)).assertFalse();
      expect(isEffortStopCoveredByThumb(3, 6, 0.6, widthVp)).assertTrue();

      // Non-overlapping 6-stop caption geometry across both narrow (204vp) and default (236vp) popovers
      const widths: number[] = [204, 236];
      for (let wi = 0; wi < widths.length; wi++) {
        const w = widths[wi];
        let prevRight = 0;
        for (let i = 0; i < 6; i++) {
          const bounds = resolveEffortCaptionBounds(i, 6, w, ORBIT_EFFORT_TRACK_INSET_VP);
          expect(bounds.widthVp > 0).assertTrue();
          expect(Math.abs(bounds.translateXVp - prevRight) < 0.001).assertTrue();
          prevRight = bounds.translateXVp + bounds.widthVp;
        }
        expect(Math.abs(prevRight - w) < 0.001).assertTrue();
      }
    });

    it('dispatches tick and sharp slider haptics cleanly', 0, () => {
      expect(normalizeOrbitHapticPreset('tick')).assertEqual('tick');
      expect(normalizeOrbitHapticPreset('sharp')).assertEqual('sharp');
      expect(resolveNativeHapticEffectId('tick')).assertEqual('haptic.clock.timer');
      expect(resolveNativeHapticEffectId('sharp')).assertEqual('haptic.effect.sharp');

      const firedEffects: string[] = [];
      const driver: OrbitNativeHapticDriver = {
        isAvailable: (): boolean => true,
        isSupportEffectSync: (_id: string): boolean => true,
        startPresetVibration: async (id: string): Promise<void> => {
          firedEffects.push(id);
        },
        startTimeVibration: async (_ms: number): Promise<void> => {}
      };
      triggerNativeHapticWithDriver('tick', driver);
      triggerNativeHapticWithDriver('sharp', driver);
      expect(firedEffects.length).assertEqual(2);
      expect(firedEffects[0]).assertEqual('haptic.clock.timer');
      expect(firedEffects[1]).assertEqual('haptic.effect.sharp');
    });
  });
}
