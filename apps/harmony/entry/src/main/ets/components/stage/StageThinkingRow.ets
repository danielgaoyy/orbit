import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { UIContext, UIUtils } from '@kit.ArkUI';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitInteractiveRowModifier,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import { OrbitDisclosureChevron, OrbitIcon } from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe
} from '../shell/DrawerGestureLogic';
import { formatElapsedDurationSec } from './StageFoldLogic';
import { TRACE_CHILD_ROW_MIN_HEIGHT_VP, TRACE_ICON_SLOT_VP } from './StageToolRow';

const THINKING_ROW_PRESS_BG_MOD: OrbitInteractiveRowModifier = orbitInteractiveRowBg(
  Color.Transparent,
  ORBIT_COLOR.headerBtnPressed,
  true
);

const THINKING_PULSE_DURATION_MS: number = 1200;

function flushThinkingUiUpdatesSafely(): void {
  try {
    UIUtils.flushUIUpdates();
  } catch (_err) {
    // Ignore outside normal flush context (e.g., mid-layout recycle).
  }
}

function applyThinkingSyncSafely(mutate: () => void): void {
  try {
    UIUtils.applySync(mutate);
  } catch (_err) {
    mutate();
  }
}

@ComponentV2
export struct StageThinkingRow {
  @Param @Require item: OrbitTimelineItemModel;
  @Param isGroupActive: boolean = false;
  @Param thoughtDurationMs: number = 0;
  @Param startedAtMs: number = 0;

  @Local private pulseOpacity: number = 1.0;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;
  private isRowAttached: boolean = false;
  private pulseRunning: boolean = false;
  private reusePulseTimerId: number = -1;

  private clearReusePulseTimer(): void {
    if (this.reusePulseTimerId !== -1) {
      clearTimeout(this.reusePulseTimerId);
      this.reusePulseTimerId = -1;
    }
  }

  @Computed
  get effectiveActiveThinking(): boolean {
    return this.item.isActiveThinking && this.isGroupActive;
  }

  @Computed
  get trimmedThoughtText(): string {
    return this.item.rawText.trim();
  }

  @Computed
  get hasThoughtText(): boolean {
    return this.trimmedThoughtText.length > 0;
  }

  aboutToReuse(): void {
    this.clearReusePulseTimer();
    this.isRowAttached = this.hasThoughtText || this.effectiveActiveThinking;
    if (!this.isRowAttached || !this.effectiveActiveThinking || this.shellStore.reducedMotion) {
      this.stopPulseAnimation(false);
      return;
    }
    // Defer starting implicit animation out of `@ReusableV2` Measure/Layout reuse pass to avoid
    // re-entrant `PipelineContext::FlushUITasks()` on active rows.
    this.reusePulseTimerId = setTimeout((): void => {
      this.reusePulseTimerId = -1;
      if (this.isRowAttached) {
        this.syncPulseAnimation();
      }
    }, 0);
  }

  aboutToRecycle(): void {
    this.clearReusePulseTimer();
    this.isRowAttached = false;
    this.stopPulseAnimation(false);
  }

  aboutToDisappear(): void {
    this.clearReusePulseTimer();
    this.isRowAttached = false;
    this.stopPulseAnimation(false);
  }

  @Monitor('item.isActiveThinking', 'isGroupActive', 'shellStore.reducedMotion')
  onPulseInputChanged(_mon: IMonitor): void {
    this.syncPulseAnimation();
  }

  private stopPulseAnimation(allowFlush: boolean = true): void {
    const wasActive = this.pulseRunning || this.pulseOpacity !== 1.0;
    this.pulseRunning = false;
    if (!wasActive) {
      return;
    }
    if (!allowFlush) {
      this.pulseOpacity = 1.0;
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      flushThinkingUiUpdatesSafely();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applyThinkingSyncSafely((): void => {
          this.pulseOpacity = 1.0;
        });
      });
    } catch (_err) {
      this.pulseOpacity = 1.0;
    }
  }

  private syncPulseAnimation(): void {
    const shouldPulse: boolean =
      this.isRowAttached && this.effectiveActiveThinking && !this.shellStore.reducedMotion;
    if (!shouldPulse) {
      if (this.pulseRunning || this.pulseOpacity !== 1.0) {
        this.stopPulseAnimation();
      }
      return;
    }
    if (this.pulseRunning) {
      return;
    }
    const durationMs: number = OrbitTheme.resolveDuration(
      THINKING_PULSE_DURATION_MS,
      this.shellStore.reducedMotion
    );
    if (durationMs <= 0) {
      this.stopPulseAnimation();
      return;
    }
    this.pulseRunning = true;
    try {
      const uiCtx: UIContext = this.getUIContext();
      flushThinkingUiUpdatesSafely();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applyThinkingSyncSafely((): void => {
          this.pulseOpacity = 1.0;
        });
      });
      flushThinkingUiUpdatesSafely();
      uiCtx.animateTo(
        {
          duration: durationMs,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate
        },
        (): void => {
          applyThinkingSyncSafely((): void => {
            this.pulseOpacity = 0.42;
          });
        }
      );
    } catch (_err) {
      this.pulseRunning = false;
      this.pulseOpacity = 1.0;
    }
  }

  private toggleExpanded(): void {
    // Apply disclosure state directly without UIContext.animateTo:
    // animated ListItem height changes inside List.maintainVisibleContentPosition(true)
    // can cause ArkUI List to jump the scroll viewport backward by multiple screens.
    this.item.detailExpanded = !this.item.detailExpanded;
    this.store.triggerHapticPreset('selection');
  }

  @Computed
  get activeElapsedLabel(): string {
    if (!this.effectiveActiveThinking) {
      return '';
    }
    const startMs: number = this.item.startedAtMs > 0 ? this.item.startedAtMs : this.startedAtMs;
    if (startMs <= 0) {
      return '';
    }
    const elapsedSec: number = Math.max(0, this.store.liveClockSec - Math.floor(startMs / 1000));
    return elapsedSec > 0 ? formatElapsedDurationSec(elapsedSec) : '';
  }

  @Computed
  get settledDurationLabel(): string {
    if (this.effectiveActiveThinking || this.thoughtDurationMs < 1000) {
      return '';
    }
    return formatElapsedDurationSec(Math.round(this.thoughtDurationMs / 1000));
  }

  @Computed
  get headerAccessibilityLabel(): Resource {
    if (this.effectiveActiveThinking) {
      return $r('app.string.stage_thinking_active');
    }
    if (this.settledDurationLabel.length > 0) {
      return $r('app.string.stage_thought_for', this.settledDurationLabel);
    }
    return $r('app.string.stage_thought_about_it');
  }

  @Builder
  private renderHeaderContent() {
    Stack({ alignContent: Alignment.Center }) {
      OrbitIcon({
        icon: OrbitGlyph.BRAIN,
        iconSize: 13,
        iconColor: ORBIT_COLOR.fgMuted
      })
        .accessibilityLevel('no')
    }
    .width(TRACE_ICON_SLOT_VP)
    .height(TRACE_ICON_SLOT_VP)
    .flexShrink(0)
    .opacity(this.effectiveActiveThinking && !this.shellStore.reducedMotion ? this.pulseOpacity : 1.0)
    .accessibilityLevel('no')

    if (this.effectiveActiveThinking) {
      if (this.activeElapsedLabel.length > 0) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.stage_thinking_prefix'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
          Text(this.activeElapsedLabel)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .flexShrink(0)
        }
        .alignItems(VerticalAlign.Center)
        .flexShrink(1)
        .opacity(!this.shellStore.reducedMotion ? this.pulseOpacity : 1.0)
      } else {
        Text($r('app.string.stage_thinking_active'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
          .opacity(!this.shellStore.reducedMotion ? this.pulseOpacity : 1.0)
      }
    } else {
      if (this.settledDurationLabel.length > 0) {
        Text($r('app.string.stage_thought_for', this.settledDurationLabel))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
      } else {
        Text($r('app.string.stage_thought_about_it'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
      }
    }

    if (this.hasThoughtText) {
      OrbitDisclosureChevron({
        expanded: this.item.detailExpanded,
        iconSize: 12,
        slotSize: TRACE_ICON_SLOT_VP,
        iconColor: ORBIT_COLOR.fgMuted
      })
        .accessibilityLevel('no')
    }
  }

  build() {
    if (this.hasThoughtText || this.effectiveActiveThinking) {
      Column({ space: 0 }) {
        if (this.hasThoughtText) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            this.renderHeaderContent()
          }
          .width('100%')
          .constraintSize({ minHeight: TRACE_CHILD_ROW_MIN_HEIGHT_VP })
          .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
          .borderRadius(OrbitTokens.RADIUS_SM)
          .attributeModifier(THINKING_ROW_PRESS_BG_MOD)
          .hoverEffect(HoverEffect.Highlight)
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText(this.headerAccessibilityLabel)
          .accessibilityStateDescription(
            this.item.detailExpanded
              ? $r('app.string.a11y_state_expanded')
              : $r('app.string.a11y_state_collapsed')
          )
          .onClick((): void => {
            guardClickAgainstDrawerSwipe((): void => {
              this.toggleExpanded();
            });
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
        } else {
          Row({ space: OrbitTokens.SPACE_SM }) {
            this.renderHeaderContent()
          }
          .width('100%')
          .constraintSize({ minHeight: TRACE_CHILD_ROW_MIN_HEIGHT_VP })
          .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
          .borderRadius(OrbitTokens.RADIUS_SM)
          .backgroundColor(Color.Transparent)
          .hoverEffect(HoverEffect.None)
          .hitTestBehavior(HitTestMode.None)
          .alignItems(VerticalAlign.Center)
        }

        if (this.item.detailExpanded && this.hasThoughtText) {
          Column() {
            Column() {
              Text(this.trimmedThoughtText)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .wordBreak(WordBreak.BREAK_WORD)
                .copyOption(CopyOptions.LocalDevice)
                .width('100%')
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
            .alignItems(HorizontalAlign.Start)
            .border({
              width: { left: 1 },
              color: ORBIT_COLOR.hairline
            })
            .clip(true)
          }
          .width('100%')
          .padding({ left: 7 })
          .margin({ bottom: OrbitTokens.SPACE_XS })
          .alignItems(HorizontalAlign.Start)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .clip(true)
      .onAppear((): void => {
        this.isRowAttached = true;
        this.syncPulseAnimation();
      })
      .onDisAppear((): void => {
        this.clearReusePulseTimer();
        this.isRowAttached = false;
        this.stopPulseAnimation(false);
      })
    }
  }
}
