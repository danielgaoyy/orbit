import { UIUtils } from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitSpanMetaFont,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe
} from '../shell/DrawerGestureLogic';
import {
  StageActivityWaveModel,
  StageActivityWavePartModel
} from './StageActivityWaveLogic';

const WAVE_VISIBLE_AREA_RATIOS: number[] = [0.0, 0.01];

const WAVE_ROW_HIT_REGION: Rectangle = {
  x: 0,
  y: -4,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

interface ActivityWaveSpanItem {
  readonly key: string;
  readonly text: ResourceStr;
  readonly isWarning: boolean;
  readonly isMedium: boolean;
}

export function resolveStageActivityWavePartResource(part: StageActivityWavePartModel): Resource {
  if (part.kind === 'awaiting_subagents') {
    return part.count === 1
      ? $r('app.string.stage_activity_awaiting_subagents', part.count)
      : $r('app.string.stage_activity_awaiting_subagents_plural', part.count);
  }
  if (part.kind === 'running_subagents') {
    return part.count === 1
      ? $r('app.string.stage_activity_running_subagents', part.count)
      : $r('app.string.stage_activity_running_subagents_plural', part.count);
  }
  if (part.kind === 'background_tasks') {
    return part.count === 1
      ? $r('app.string.stage_activity_background_tasks', part.count)
      : $r('app.string.stage_activity_background_tasks_plural', part.count);
  }
  if (part.kind === 'timers') {
    return part.count === 1
      ? $r('app.string.stage_activity_timers', part.count)
      : $r('app.string.stage_activity_timers_plural', part.count);
  }
  return $r('app.string.stage_activity_goal');
}

export function resolveStageActivityWaveLeadingSymbol(summary: StageActivityWaveModel): Resource {
  if (summary.isWarning) {
    return $r('sys.symbol.exclamationmark_triangle');
  }
  if (summary.runningSubagentCount > 0) {
    return $r('sys.symbol.person_2');
  }
  if (summary.backgroundTaskCount > 0 || summary.armedTimerCount > 0) {
    return $r('sys.symbol.clock');
  }
  return $r('sys.symbol.dart_target');
}

/**
 * Shared bottom live-activity status line rendered beneath the final turn in both the main
 * `StreamStage` and secondary conversation viewports (`StageScopedRowsList` for subagent/peer tabs).
 *
 * Parity with Desktop `StageActivityWave` & iOS `StageActivityWaveView`:
 * - Explicit `.font(orbitSpanMetaFont(...))` and `.fontColor(...)` on every `Span` so ArkUI
 *   never drops inherited modifier styling inside mixed `Span` children.
 * - Stable content-derived `ForEach` keys (`part.key`) so live count/category transitions always
 *   re-render immediately even when the number of segments stays unchanged.
 * - Renders concise single-task `secondaryHint` (`· <title/command>`) and calm GPU opacity shimmer
 *   honoring `reducedMotion`, modal visibility, offscreen visibility, and background mode.
 */
@ComponentV2
export struct StageActivityWaveRow {
  @Param @Require summary: StageActivityWaveModel;
  @Param shouldShimmer: boolean = false;
  @Param appBackgroundSeq: number = 0;
  @Param isModalOpen: boolean = false;
  @Param interactive: boolean = true;
  @Event onAction: () => void = (): void => {};

  @Local private shimmerOpacity: number = 0.95;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private isAttached: boolean = false;
  private isVisibleOnScreen: boolean = true;
  private shimmerRunning: boolean = false;
  private shimmerTimerId: number = -1;
  private pausedByBackgroundSeq: number = -1;

  aboutToAppear(): void {
    this.isAttached = true;
    this.scheduleShimmerSync();
  }

  aboutToDisappear(): void {
    this.isAttached = false;
    this.stopShimmerDirect();
  }

  @Monitor('shouldShimmer', 'isModalOpen', 'summary')
  onShimmerGateChanged(_mon: IMonitor): void {
    if (this.shouldShimmer && !this.isModalOpen && !this.store.isInBackgroundMode()) {
      this.pausedByBackgroundSeq = -1;
    }
    this.scheduleShimmerSync();
  }

  @Monitor('appBackgroundSeq')
  onAppBackgroundSeqChanged(_mon: IMonitor): void {
    this.pausedByBackgroundSeq = this.appBackgroundSeq;
    this.stopShimmerDirect();
  }

  private clearShimmerTimer(): void {
    if (this.shimmerTimerId !== -1) {
      clearTimeout(this.shimmerTimerId);
      this.shimmerTimerId = -1;
    }
  }

  private isShimmerEligible(): boolean {
    return (
      this.isAttached &&
      this.isVisibleOnScreen &&
      this.shouldShimmer &&
      !this.summary.isWarning &&
      !this.isModalOpen &&
      !this.store.isInBackgroundMode() &&
      this.pausedByBackgroundSeq !== this.appBackgroundSeq
    );
  }

  private stopShimmerDirect(): void {
    this.clearShimmerTimer();
    this.shimmerRunning = false;
    if (this.shimmerOpacity !== 0.95) {
      this.shimmerOpacity = 0.95;
    }
  }

  private scheduleShimmerSync(): void {
    this.clearShimmerTimer();
    if (!this.isShimmerEligible()) {
      this.stopShimmerDirect();
      return;
    }
    if (this.shimmerRunning) {
      return;
    }
    // Always defer starting implicit animation out of `@Monitor` / `onAppear` / Measure passes.
    this.shimmerTimerId = setTimeout((): void => {
      this.shimmerTimerId = -1;
      this.startShimmerDeferred();
    }, 0);
  }

  private startShimmerDeferred(): void {
    if (!this.isShimmerEligible() || this.shimmerRunning) {
      return;
    }
    this.shimmerRunning = true;
    this.shimmerOpacity = 0.95;
    try {
      const uiCtx: UIContext = this.getUIContext();
      uiCtx.animateTo(
        {
          duration: 1800,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate
        },
        (): void => {
          try {
            UIUtils.applySync((): void => {
              this.shimmerOpacity = 0.5;
            });
          } catch (_syncErr) {
            this.shimmerOpacity = 0.5;
          }
        }
      );
    } catch (_err) {
      this.shimmerRunning = false;
      this.shimmerOpacity = 0.95;
    }
  }

  private effectiveContentOpacity(): number {
    return !this.summary.isWarning && this.shouldShimmer && !this.isModalOpen
      ? this.shimmerOpacity
      : 1.0;
  }

  @Computed
  get spanItems(): ActivityWaveSpanItem[] {
    const out: ActivityWaveSpanItem[] = [];
    const parts = this.summary.parts;
    for (let i = 0; i < parts.length; i += 1) {
      if (i > 0) {
        out.push({
          key: `sep:${i}:${parts[i].key}`,
          text: ' · ',
          isWarning: false,
          isMedium: false
        });
      }
      out.push({
        key: `part:${parts[i].key}`,
        text: resolveStageActivityWavePartResource(parts[i]),
        isWarning: parts[i].isWarning,
        isMedium: true
      });
    }
    const hint = this.summary.secondaryHint;
    if (hint !== null && hint.length > 0) {
      out.push({
        key: `hint_sep:${hint}`,
        text: ' · ',
        isWarning: false,
        isMedium: false
      });
      out.push({
        key: `hint:${hint}`,
        text: hint,
        isWarning: false,
        isMedium: false
      });
    }
    return out;
  }

  private primaryAccessibilityResource(): Resource {
    if (this.summary.parts.length > 0) {
      return resolveStageActivityWavePartResource(this.summary.parts[0]);
    }
    return $r('app.string.stage_activity_goal');
  }

  build() {
    Row({ space: OrbitTokens.SPACE_XS }) {
      SymbolGlyph(resolveStageActivityWaveLeadingSymbol(this.summary))
        .fontSize(13)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([
          this.summary.isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgMuted
        ])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .opacity(this.effectiveContentOpacity())
        .flexShrink(0)
        .accessibilityLevel('no')

      Text() {
        ForEach(
          this.spanItems,
          (item: ActivityWaveSpanItem): void => {
            Span(item.text)
              .font(orbitSpanMetaFont(item.isMedium ? FontWeight.Medium : FontWeight.Normal))
              .fontColor(item.isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgMuted)
          },
          (item: ActivityWaveSpanItem): string => item.key
        )
      }
        .attributeModifier(
          orbitTextMeta(
            this.summary.isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgMuted,
            FontWeight.Medium
          )
        )
        .fontFeature('"tnum" 1')
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .opacity(this.effectiveContentOpacity())
        .layoutWeight(1)

      if (this.interactive) {
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(11)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([
            this.summary.isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgMuted
          ])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .opacity(this.summary.isWarning ? 0.9 : 0.72)
          .flexShrink(0)
          .accessibilityLevel('no')
      }
    }
    .width('100%')
    .constraintSize({
      maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH,
      minHeight: OrbitTokens.CONTROL_PILL_MD
    })
    .responseRegion(WAVE_ROW_HIT_REGION)
    .padding({
      left: OrbitTokens.SPACE_XS,
      right: OrbitTokens.SPACE_XS,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .margin({ top: OrbitTokens.SPACE_XS })
    .borderRadius(OrbitTokens.RADIUS_SM)
    .attributeModifier(
      this.interactive
        ? orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed)
        : orbitInteractiveRowBg(Color.Transparent, Color.Transparent)
    )
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .accessibilityText(this.primaryAccessibilityResource())
    .onAppear((): void => {
      this.isAttached = true;
      if (!this.store.isInBackgroundMode()) {
        this.pausedByBackgroundSeq = -1;
      }
      this.scheduleShimmerSync();
    })
    .onDisAppear((): void => {
      this.isAttached = false;
      this.stopShimmerDirect();
    })
    .onVisibleAreaChange(
      WAVE_VISIBLE_AREA_RATIOS,
      (isExpanding: boolean, currentRatio: number): void => {
        const visible = currentRatio > 0;
        this.isVisibleOnScreen = visible;
        if (!visible) {
          this.stopShimmerDirect();
          return;
        }
        if (isExpanding && !this.store.isInBackgroundMode()) {
          this.pausedByBackgroundSeq = -1;
        }
        this.scheduleShimmerSync();
      }
    )
    .onClick((): void => {
      if (!this.interactive) {
        return;
      }
      guardClickAgainstDrawerSwipe((): void => {
        this.onAction();
      });
    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
  }
}
