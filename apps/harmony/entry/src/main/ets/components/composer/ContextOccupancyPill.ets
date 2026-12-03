import {
  ContextOccupancyBreakdownDto,
  ContextOccupancySegmentDto
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitStageStore } from '../../model/stores/OrbitStageStore';
import {
  OrbitTokens,
  orbitButtonMeta,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';
import {
  ContextOccupancyLevel,
  resolveContextOccupancyLevel
} from './ComposerDispatchLogic';

function formatCompactTokens(tokens: number): string {
  if (tokens >= 1_000_000) {
    return `${(tokens / 1_000_000).toFixed(1)}M`;
  }
  if (tokens >= 1_000) {
    return `${(tokens / 1_000).toFixed(1)}k`;
  }
  return `${tokens}`;
}

@ComponentV2
export struct ContextOccupancyPill {
  @Local private showBreakdownPopup: boolean = false;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  @Local private stageStore: OrbitStageStore = OrbitHarmonyStore.getInstance().stageStore;

  private pollTimerId: number = -1;
  private wasActiveRunning: boolean = false;

  aboutToAppear(): void {
    void this.store.refreshContextOccupancy();
    this.syncPollTimer();
  }

  aboutToDisappear(): void {
    this.clearPollTimer();
  }

  @Monitor('fleetStore.selectedHostId', 'store.selectedAgentId', 'store.composerModel', 'stageStore.activeRevision')
  onSessionContextChanged(_mon: IMonitor): void {
    if (
      this.store.contextOccupancyHostId !== this.store.selectedHostId ||
      this.store.contextOccupancyAgentId !== this.store.selectedAgentId
    ) {
      this.showBreakdownPopup = false;
    }
    this.syncPollTimer();
  }

  private clearPollTimer(): void {
    if (this.pollTimerId !== -1) {
      clearInterval(this.pollTimerId);
      this.pollTimerId = -1;
    }
  }

  private syncPollTimer(): void {
    const running = this.store.isActiveAgentRunning() && this.store.selectedAgentId.length > 0;
    if (running) {
      this.wasActiveRunning = true;
      if (this.pollTimerId === -1) {
        this.pollTimerId = setInterval(() => {
          if (this.store.isActiveAgentRunning()) {
            void this.store.refreshContextOccupancy();
          }
        }, 10_000);
      }
    } else {
      const justSettled = this.wasActiveRunning;
      this.wasActiveRunning = false;
      this.clearPollTimer();
      if (justSettled && this.store.selectedAgentId.length > 0) {
        void this.store.refreshContextOccupancy();
      }
    }
  }

  @Computed
  get occupancy(): ContextOccupancyBreakdownDto | null {
    const occ = this.store.contextOccupancy;
    if (
      occ === null ||
      this.store.contextOccupancyHostId !== this.store.selectedHostId ||
      this.store.contextOccupancyAgentId !== this.store.selectedAgentId
    ) {
      return null;
    }
    return occ;
  }

  @Computed
  get roundedPercent(): number {
    if (this.occupancy === null) {
      return 0;
    }
    return Math.max(0, Math.min(100, Math.round(this.occupancy.occupancy_percent)));
  }

  @Computed
  get level(): ContextOccupancyLevel {
    if (this.occupancy === null) {
      return 'normal';
    }
    // Strictly evaluate against RAW float percentage (69.9 -> normal, 89.5 -> warning).
    return resolveContextOccupancyLevel(this.occupancy.occupancy_percent);
  }

  private pillFgColor(): ResourceColor {
    if (this.level === 'critical') {
      return this.store.palette.statusDanger;
    }
    if (this.level === 'warning') {
      return this.store.palette.statusWarning;
    }
    return this.store.palette.fgMuted;
  }

  private pillBgColor(): ResourceColor {
    if (this.level === 'critical') {
      return this.store.palette.statusDangerSoft;
    }
    if (this.level === 'warning') {
      return this.store.palette.statusWarningSoft;
    }
    return this.store.palette.subtleSurface;
  }

  @Builder
  private buildBreakdownPopover() {
    if (this.occupancy !== null) {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Text('Context Window')
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
            .layoutWeight(1)
          Text(`${this.roundedPercent}%`)
            .attributeModifier(orbitTextMono(this.pillFgColor(), FontWeight.Bold))
        }
        .width('100%')

        Progress({
          value: this.roundedPercent,
          total: 100,
          type: ProgressType.Linear
        })
          .color(this.pillFgColor())
          .backgroundColor(this.store.palette.subtleSurface)
          .width('100%')
          .height(6)

        Text(
          `${formatCompactTokens(this.occupancy.total_used_tokens)} / ${formatCompactTokens(this.occupancy.context_window_tokens)} tokens`
        )
          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
          .width('100%')

        if (this.occupancy.segments.length > 0) {
          Column({ space: 4 }) {
            ForEach(
              this.occupancy.segments,
              (seg: ContextOccupancySegmentDto) => {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text(seg.label)
                    .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(`${formatCompactTokens(seg.tokens)} (${Math.round(seg.percent)}%)`)
                    .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                }
                .width('100%')
              },
              (seg: ContextOccupancySegmentDto): string => `occ_${seg.category}_${seg.label}`
            )
          }
          .width('100%')
        }

        if (this.level === 'critical') {
          Button(
            this.store.compactContextBusy ? 'Compacting…' : '/compact Context Now',
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .attributeModifier(
              orbitButtonMeta(this.store.palette.onAccent, this.store.palette.statusDanger)
            )
            .width('100%')
            .height(OrbitTokens.CONTROL_SM)
            .onClick(() => {
              this.showBreakdownPopup = false;
              void this.store.compactActiveAgentContext(
                this.store.selectedHostId,
                this.store.selectedAgentId
              );
            })
        } else if (this.level === 'warning') {
          Button(
            this.store.compactContextBusy ? 'Compacting…' : '/compact Context',
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .attributeModifier(
              orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
            )
            .width('100%')
            .height(OrbitTokens.CONTROL_PILL_MD)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .onClick(() => {
              this.showBreakdownPopup = false;
              void this.store.compactActiveAgentContext(
                this.store.selectedHostId,
                this.store.selectedAgentId
              );
            })
        }
      }
      .width(228)
      .padding(OrbitTokens.SPACE_MD)
      .alignItems(HorizontalAlign.Start)
    }
  }

  build() {
    if (
      !this.store.isNewSessionDraft &&
      this.store.selectedAgentId.length > 0 &&
      this.occupancy !== null &&
      this.occupancy.context_window_tokens > 0
    ) {
      Button({ type: ButtonType.Capsule, stateEffect: true }) {
        Row({ space: 4 }) {
          if (this.level === 'critical') {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_triangle_alert'),
              iconSize: 11,
              iconColor: this.store.palette.statusDanger
            })
          }
          Text(`${this.roundedPercent}%`)
            .attributeModifier(orbitTextMono(this.pillFgColor(), FontWeight.Medium))
        }
        .alignItems(VerticalAlign.Center)
      }
      .height(24)
      .padding({ left: 7, right: 7 })
      .backgroundColor(this.pillBgColor())
      .accessibilityText(`Context occupancy ${this.roundedPercent}%`)
      .bindPopup(this.showBreakdownPopup, {
        builder: this.buildBreakdownPopover(),
        placement: Placement.Top,
        enableArrow: true,
        targetSpace: OrbitTokens.SPACE_SM,
        radius: 12,
        shadow: ShadowStyle.OUTER_DEFAULT_MD,
        popupColor: this.store.palette.listCard,
        autoCancel: true,
        onStateChange: (ev) => {
          if (!ev.isVisible) {
            this.showBreakdownPopup = false;
          }
        }
      })
      .onClick(() => {
        this.showBreakdownPopup = !this.showBreakdownPopup;
        if (this.showBreakdownPopup) {
          void this.store.refreshContextOccupancy();
        }
        this.store.triggerHapticPreset('selection');
      })
    }
  }
}
