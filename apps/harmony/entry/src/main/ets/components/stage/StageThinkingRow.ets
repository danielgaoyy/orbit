import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitTokens, orbitSpanMetaFont, orbitTextMeta } from '../../theme/OrbitTokens';
import { formatElapsedDurationSec } from './StageFoldLogic';

@ComponentV2
export struct StageThinkingRow {
  @Param item: OrbitTimelineItemModel = new OrbitTimelineItemModel({ item_type: 'assistant_thinking', seq: 0 });
  @Param thoughtDurationMs: number = 0;
  @Param startedAtMs: number = 0;

  @Local private pulseOpacity: number = 1.0;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  aboutToAppear(): void {
    this.syncPulseAnimation();
  }

  @Monitor('item.isActiveThinking', 'shellStore.reducedMotion')
  onPulseInputChanged(_mon: IMonitor): void {
    this.syncPulseAnimation();
  }

  private syncPulseAnimation(): void {
    if (this.item.isActiveThinking && !this.shellStore.reducedMotion) {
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
      this.pulseOpacity = 1.0;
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
    if (!this.item.isActiveThinking) {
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
    if (this.item.isActiveThinking || this.thoughtDurationMs < 1000) {
      return '';
    }
    return formatElapsedDurationSec(Math.round(this.thoughtDurationMs / 1000));
  }

  build() {
    if (this.item.rawText.trim().length > 0 || this.item.isActiveThinking) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Image($r('app.media.orbit_thinking'))
            .width(14)
            .height(14)
            .objectFit(ImageFit.Contain)
            .fillColor($r('app.color.icon_tertiary'))
            .opacity(this.item.isActiveThinking && !this.store.reducedMotion ? this.pulseOpacity : 1.0)
            .draggable(false)

          if (this.item.isActiveThinking) {
            if (this.activeElapsedLabel.length > 0) {
              Text() {
                Span($r('app.string.stage_thinking_prefix'))
                  .font(orbitSpanMetaFont(FontWeight.Medium))
                  .fontColor(this.store.palette.fgSecondary)
                Span(` ${this.activeElapsedLabel}`)
                  .font(orbitSpanMetaFont(FontWeight.Medium))
                  .fontColor(this.store.palette.fgSecondary)
              }
              .opacity(!this.store.reducedMotion ? this.pulseOpacity : 1.0)
            } else {
              Text($r('app.string.stage_thinking_active'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
                .opacity(!this.store.reducedMotion ? this.pulseOpacity : 1.0)
            }
          } else {
            if (this.settledDurationLabel.length > 0) {
              Text() {
                Span($r('app.string.stage_thought_settled'))
                  .font(orbitSpanMetaFont(FontWeight.Medium))
                  .fontColor(this.store.palette.fgSecondary)
                Span(` ${this.settledDurationLabel}`)
                  .font(orbitSpanMetaFont(FontWeight.Medium))
                  .fontColor(this.store.palette.fgSecondary)
              }
            } else {
              Text($r('app.string.stage_thought_settled'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
            }
          }

          if (this.item.rawText.trim().length > 0) {
            SymbolGlyph(
              this.item.detailExpanded
                ? $r('sys.symbol.chevron_down')
                : $r('sys.symbol.chevron_right')
            )
              .fontSize(12)
              .fontColor([this.store.palette.fgMuted])
          }
        }
        .constraintSize({ minHeight: 36 })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          if (this.item.rawText.trim().length > 0) {
            this.toggleExpanded();
          }
        })

        if (this.item.detailExpanded && this.item.rawText.trim().length > 0) {
          Column() {
            Text(this.item.rawText.trim())
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              .copyOption(CopyOptions.LocalDevice)
              .padding({ left: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_XS })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .border({
            width: { left: 2 },
            color: this.store.palette.hairline
          })
          .clip(true)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
    }
  }
}
