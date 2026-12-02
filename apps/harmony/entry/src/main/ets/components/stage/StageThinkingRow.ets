import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { ORBIT_COLOR, OrbitTokens, orbitSpanMetaFont, orbitTextMeta } from '../../theme/OrbitTokens';
import { OrbitDisclosureChevron, OrbitIcon } from '../common/OrbitCommonControls';
import { formatElapsedDurationSec } from './StageFoldLogic';

@ComponentV2
export struct StageThinkingRow {
  @Param @Require item: OrbitTimelineItemModel;
  @Param isGroupActive: boolean = false;
  @Param thoughtDurationMs: number = 0;
  @Param startedAtMs: number = 0;

  @Local private pulseOpacity: number = 1.0;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  @Computed
  get effectiveActiveThinking(): boolean {
    return this.item.isActiveThinking && this.isGroupActive;
  }

  aboutToAppear(): void {
    this.syncPulseAnimation();
  }

  aboutToDisappear(): void {
    this.stopPulseAnimation();
  }

  @Monitor('item.isActiveThinking', 'isGroupActive', 'shellStore.reducedMotion')
  onPulseInputChanged(_mon: IMonitor): void {
    this.syncPulseAnimation();
  }

  private stopPulseAnimation(): void {
    try {
      this.getUIContext().animateTo({ duration: 0, curve: Curve.Linear }, () => {
        this.pulseOpacity = 1.0;
      });
    } catch (_err) {
      this.pulseOpacity = 1.0;
    }
  }

  private syncPulseAnimation(): void {
    if (this.effectiveActiveThinking && !this.shellStore.reducedMotion) {
      this.pulseOpacity = 1.0;
      this.getUIContext().animateTo(
        {
          duration: 1200,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate
        },
        () => {
          this.pulseOpacity = 0.42;
        }
      );
    } else {
      this.stopPulseAnimation();
    }
  }

  private toggleExpanded(): void {
    const duration = this.store.reducedMotion ? 0 : 180;
    if (duration > 0) {
      this.getUIContext().animateTo({ duration: duration, curve: Curve.EaseInOut }, () => {
        this.item.detailExpanded = !this.item.detailExpanded;
      });
    } else {
      this.item.detailExpanded = !this.item.detailExpanded;
    }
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
    const elapsedSec = Math.max(0, this.store.liveClockSec - Math.floor(startMs / 1000));
    return elapsedSec > 0 ? formatElapsedDurationSec(elapsedSec) : '';
  }

  @Computed
  get settledDurationLabel(): string {
    if (this.effectiveActiveThinking || this.thoughtDurationMs < 1000) {
      return '';
    }
    return formatElapsedDurationSec(Math.round(this.thoughtDurationMs / 1000));
  }

  build() {
    if (this.item.rawText.trim().length > 0 || this.effectiveActiveThinking) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_brain'),
            iconSize: 14,
            iconColor: ORBIT_COLOR.fgMuted
          })
            .opacity(this.effectiveActiveThinking && !this.store.reducedMotion ? this.pulseOpacity : 1.0)

          if (this.effectiveActiveThinking) {
            if (this.activeElapsedLabel.length > 0) {
              Text() {
                Span($r('app.string.stage_thinking_prefix'))
                  .font(orbitSpanMetaFont(FontWeight.Medium))
                  .fontColor(ORBIT_COLOR.fgSecondary)
                Span(` ${this.activeElapsedLabel}`)
                  .font(orbitSpanMetaFont(FontWeight.Medium))
                  .fontColor(ORBIT_COLOR.fgSecondary)
              }
              .opacity(!this.store.reducedMotion ? this.pulseOpacity : 1.0)
            } else {
              Text($r('app.string.stage_thinking_active'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                .opacity(!this.store.reducedMotion ? this.pulseOpacity : 1.0)
            }
          } else {
            if (this.settledDurationLabel.length > 0) {
              Text($r('app.string.stage_thought_for', this.settledDurationLabel))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
            } else {
              Text($r('app.string.stage_thought_about_it'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
            }
          }

          if (this.item.rawText.trim().length > 0) {
            OrbitDisclosureChevron({
              expanded: this.item.detailExpanded,
              iconSize: 12,
              slotSize: 16,
              iconColor: ORBIT_COLOR.fgMuted
            })
          }
        }
        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
        .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          if (this.item.rawText.trim().length > 0) {
            this.toggleExpanded();
          }
        })

        if (this.item.detailExpanded && this.item.rawText.trim().length > 0) {
          Column() {
            Column() {
              Text(this.item.rawText.trim())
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
          .padding({ left: 6 })
          .alignItems(HorizontalAlign.Start)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
    }
  }
}
