import { UIContext, UIUtils } from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitInteractiveRowBg,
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

const WAVE_SHIMMER_FPS_RANGE: ExpectedFrameRateRange = {
  expected: 30,
  min: 15,
  max: 30
};

const WAVE_ROW_HIT_REGION: Rectangle = {
  x: 0,
  y: -8,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

interface ActivityWaveSegmentItem {
  readonly key: string;
  readonly text: ResourceStr;
  readonly isSeparator: boolean;
  readonly isWarning: boolean;
}

export function resolveStageActivityWavePartResource(part: StageActivityWavePartModel): Resource {
  if (part.kind === 'awaiting_subagents') {
    return part.count === 1
      ? $r('app.string.stage_activitySubagentAwaitingOne')
      : $r('app.string.stage_activitySubagentAwaitingMany', part.count);
  }
  if (part.kind === 'running_subagents') {
    return part.count === 1
      ? $r('app.string.stage_activitySubagentRunningOne')
      : $r('app.string.stage_activitySubagentRunningMany', part.count);
  }
  if (part.kind === 'background_tasks') {
    return part.count === 1
      ? $r('app.string.stage_activityBgTaskRunningOne')
      : $r('app.string.stage_activityBgTaskRunningMany', part.count);
  }
  if (part.kind === 'timers') {
    return part.count === 1
      ? $r('app.string.stage_activityTimerWaitingOne')
      : $r('app.string.stage_activityTimerWaitingMany', part.count);
  }
  return $r('app.string.stage_activityGoalActive');
}

/**
 * Minimal bottom status line rendered beneath the final turn in both the main `StreamStage`
 * and secondary conversation viewports (`StageScopedRowsList` for subagent/peer tabs).
 *
 * 1:1 parity with Desktop `StageActivityWave` (`apps/desktop/src/components/stage/stage-activity-wave.tsx`):
 * - Quiet pure-text status line with zero leading icon, zero trailing chevron, and zero pill chrome.
 * - Normal parts render in `fgPrimary` regular weight with calm `1.0 <-> 0.48` GPU shimmer (30fps);
 *   blocking `awaiting_permission` parts render in steady `statusWarning` medium weight;
 *   separators (` · `) and single-task `secondaryHint` render in steady `fgMuted`.
 * - Honors `reducedMotion`, modal visibility, offscreen visibility, and background mode.
 */
@ComponentV2
export struct StageActivityWaveRow {
  @Param @Require summary: StageActivityWaveModel;
  @Param shouldShimmer: boolean = false;
  @Param appBackgroundSeq: number = 0;
  @Param isModalOpen: boolean = false;
  @Param interactive: boolean = true;
  @Event onAction: () => void = (): void => {};

  @Local private shimmerOpacity: number = 1.0;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private isAttached: boolean = false;
  private isVisibleOnScreen: boolean = true;
  private shimmerRunning: boolean = false;
  private shimmerTimerId: number = -1;
  private pausedByBackgroundSeq: number = -1;

  aboutToDisappear(): void {
    this.isAttached = false;
    this.stopShimmerDirect(false);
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
    if (this.store.isAppInBackground) {
      this.pausedByBackgroundSeq = this.appBackgroundSeq;
      this.stopShimmerDirect(true);
    } else {
      this.pausedByBackgroundSeq = -1;
      this.scheduleShimmerSync();
    }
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
      this.summary.hasNormalPart &&
      !this.isModalOpen &&
      !this.store.isInBackgroundMode() &&
      this.pausedByBackgroundSeq !== this.appBackgroundSeq
    );
  }

  private stopShimmerDirect(resetState: boolean): void {
    this.clearShimmerTimer();
    this.shimmerRunning = false;
    if (resetState && this.shimmerOpacity !== 1.0) {
      this.shimmerOpacity = 1.0;
    }
  }

  private scheduleShimmerSync(): void {
    this.clearShimmerTimer();
    if (!this.isShimmerEligible()) {
      this.stopShimmerDirect(true);
      return;
    }
    if (this.shimmerRunning) {
      return;
    }
    // Defer starting infinite RenderService animation out of `@Monitor` / `onAppear` passes.
    this.shimmerTimerId = setTimeout((): void => {
      this.shimmerTimerId = -1;
      this.startShimmerDeferred();
    }, 16);
  }

  private startShimmerDeferred(): void {
    if (!this.isShimmerEligible() || this.shimmerRunning) {
      return;
    }
    this.shimmerRunning = true;
    this.shimmerOpacity = 1.0;
    try {
      const uiCtx: UIContext = this.getUIContext();
      uiCtx.animateTo(
        {
          duration: 1800,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate,
          expectedFrameRateRange: WAVE_SHIMMER_FPS_RANGE
        },
        (): void => {
          try {
            UIUtils.applySync((): void => {
              this.shimmerOpacity = 0.48;
            });
          } catch (_syncErr) {
            this.shimmerOpacity = 0.48;
          }
        }
      );
    } catch (_err) {
      this.shimmerRunning = false;
      this.shimmerOpacity = 1.0;
    }
  }

  private effectiveNormalPartOpacity(): number {
    return this.summary.hasNormalPart && this.shouldShimmer && !this.isModalOpen
      ? this.shimmerOpacity
      : 1.0;
  }

  @Computed
  get hasSecondaryHint(): boolean {
    return (
      this.summary.parts.length === 1 &&
      this.summary.secondaryHint !== null &&
      this.summary.secondaryHint.length > 0
    );
  }

  @Computed
  get segmentItems(): ActivityWaveSegmentItem[] {
    const out: ActivityWaveSegmentItem[] = [];
    const parts = this.summary.parts;
    for (let i = 0; i < parts.length; i += 1) {
      if (i > 0) {
        out.push({
          key: `sep:${i}:${parts[i].key}`,
          text: ' · ',
          isSeparator: true,
          isWarning: false
        });
      }
      out.push({
        key: `part:${parts[i].key}`,
        text: resolveStageActivityWavePartResource(parts[i]),
        isSeparator: false,
        isWarning: parts[i].isWarning
      });
    }
    return out;
  }

  private primaryAccessibilityResource(): Resource {
    if (this.summary.parts.length > 0) {
      return resolveStageActivityWavePartResource(this.summary.parts[0]);
    }
    return $r('app.string.stage_activityGoalActive');
  }

  build() {
    Row() {
      if (this.hasSecondaryHint) {
        // Single-part + concise task/timer hint (`1 个后台任务运行中 · cargo test…`):
        // primary status shimmers in `fgPrimary` while `· <hint>` truncates cleanly in steady `fgMuted`.
        Row({ space: 0 }) {
          Text(resolveStageActivityWavePartResource(this.summary.parts[0]))
            .attributeModifier(
              orbitTextMeta(
                this.summary.parts[0].isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgPrimary,
                this.summary.parts[0].isWarning ? FontWeight.Medium : FontWeight.Normal
              )
            )
            .lineHeight(OrbitTokens.LINE_HEIGHT_META)
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .opacity(this.summary.parts[0].isWarning ? 1.0 : this.effectiveNormalPartOpacity())
            .flexShrink(0)

          Text(` · ${this.summary.secondaryHint ?? ''}`)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Normal))
            .lineHeight(OrbitTokens.LINE_HEIGHT_META)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      } else {
        Flex({
          wrap: FlexWrap.Wrap,
          alignItems: ItemAlign.Center,
          justifyContent: FlexAlign.Start
        }) {
          ForEach(
            this.segmentItems,
            (seg: ActivityWaveSegmentItem): void => {
              Text(seg.text)
                .attributeModifier(
                  orbitTextMeta(
                    seg.isSeparator
                      ? ORBIT_COLOR.fgMuted
                      : (seg.isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgPrimary),
                    seg.isWarning ? FontWeight.Medium : FontWeight.Normal
                  )
                )
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .opacity(
                  seg.isSeparator || seg.isWarning
                    ? 1.0
                    : this.effectiveNormalPartOpacity()
                )
            },
            (seg: ActivityWaveSegmentItem): string => seg.key
          )
        }
        .width('100%')
      }
    }
    .width('100%')
    .constraintSize({
      maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH,
      minHeight: 24
    })
    .responseRegion(WAVE_ROW_HIT_REGION)
    .padding({
      left: 0,
      right: 0,
      top: OrbitTokens.SPACE_MICRO,
      bottom: OrbitTokens.SPACE_MICRO
    })
    .margin({
      top: OrbitTokens.SPACE_MD,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(OrbitTokens.RADIUS_SM)
    .attributeModifier(
      this.interactive
        ? orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed)
        : orbitInteractiveRowBg(Color.Transparent, Color.Transparent)
    )
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityRole(this.interactive ? AccessibilityRoleType.BUTTON : AccessibilityRoleType.TEXT)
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
      this.stopShimmerDirect(false);
    })
    .onVisibleAreaChange(
      WAVE_VISIBLE_AREA_RATIOS,
      (isExpanding: boolean, currentRatio: number): void => {
        const visible = currentRatio > 0;
        this.isVisibleOnScreen = visible;
        if (!visible) {
          this.stopShimmerDirect(true);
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
