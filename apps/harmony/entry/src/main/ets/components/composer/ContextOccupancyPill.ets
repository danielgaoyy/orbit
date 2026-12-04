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

function resolveOccupancySegmentLabel(seg: ContextOccupancySegmentDto): ResourceStr {
  switch (seg.category) {
    case 'system_tools':
      return $r('app.string.context_seg_system_tools');
    case 'instructions':
      return $r('app.string.context_seg_instructions');
    case 'rules':
      return $r('app.string.context_seg_rules');
    case 'skills':
      return $r('app.string.context_seg_skills');
    case 'history':
      return $r('app.string.context_seg_history');
    case 'tool_outputs':
      return $r('app.string.context_seg_tool_outputs');
    case 'reasoning':
      return $r('app.string.context_seg_reasoning');
    case 'free':
      return $r('app.string.context_seg_free');
    default:
      return seg.label;
  }
}

@ComponentV2
export struct ContextOccupancyPill {
  @Local private showBreakdownPopup: boolean = false;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  @Local private stageStore: OrbitStageStore = OrbitHarmonyStore.getInstance().stageStore;

  private pollTimerId: number = -1;
  private wasActiveRunning: boolean = false;
  private lastSessionKey: string = '';
  private lastModel: string = '';
  private lastSettledSeq: number = -1;

  aboutToAppear(): void {
    const hostId = this.store.selectedHostId;
    const agentId = this.store.isNewSessionDraft ? '' : this.store.selectedAgentId;
    const hasSession = !this.store.isNewSessionDraft && hostId.length > 0 && agentId.length > 0;
    const running = hasSession && this.store.isActiveAgentRunning();
    this.lastSessionKey = `${hostId}::${agentId}`;
    this.lastModel = this.store.composerModel;
    this.lastSettledSeq = this.store.currentAgent?.latest_seq ?? -1;
    this.wasActiveRunning = running;
    this.syncPollTimerForState(running);
    if (hasSession) {
      void this.store.refreshContextOccupancy();
    }
  }

  aboutToDisappear(): void {
    this.clearPollTimer();
  }

  @Monitor(
    'fleetStore.selectedHostId',
    'store.selectedAgentId',
    'store.isNewSessionDraft',
    'store.composerModel',
    'stageStore.activeRevision',
    'store.currentAgent'
  )
  onSessionContextChanged(_mon: IMonitor): void {
    const hostId = this.store.selectedHostId;
    const agentId = this.store.isNewSessionDraft ? '' : this.store.selectedAgentId;
    const nextSessionKey = `${hostId}::${agentId}`;
    const hasSession = !this.store.isNewSessionDraft && hostId.length > 0 && agentId.length > 0;
    const running = hasSession && this.store.isActiveAgentRunning();
    const currentSeq = this.store.currentAgent?.latest_seq ?? -1;
    const currentModel = this.store.composerModel;

    if (nextSessionKey !== this.lastSessionKey) {
      this.lastSessionKey = nextSessionKey;
      this.showBreakdownPopup = false;
      this.wasActiveRunning = running;
      this.lastModel = currentModel;
      this.lastSettledSeq = currentSeq;
      this.syncPollTimerForState(running);
      if (hasSession) {
        void this.store.refreshContextOccupancy();
      }
      return;
    }

    const justSettled = this.wasActiveRunning && !running;
    this.wasActiveRunning = running;
    this.syncPollTimerForState(running);

    if (!hasSession) {
      this.showBreakdownPopup = false;
      this.lastModel = currentModel;
      this.lastSettledSeq = currentSeq;
      return;
    }

    const modelChanged = currentModel !== this.lastModel;
    const settledAdvanced = !running && (justSettled || currentSeq !== this.lastSettledSeq);
    this.lastModel = currentModel;
    if (!running) {
      this.lastSettledSeq = currentSeq;
    }
    if (modelChanged || settledAdvanced) {
      void this.store.refreshContextOccupancy();
    }
  }

  private clearPollTimer(): void {
    if (this.pollTimerId !== -1) {
      clearInterval(this.pollTimerId);
      this.pollTimerId = -1;
    }
  }

  private syncPollTimerForState(running: boolean): void {
    if (running) {
      if (this.pollTimerId === -1) {
        this.pollTimerId = setInterval(() => {
          if (this.store.isActiveAgentRunning()) {
            void this.store.refreshContextOccupancy();
          }
        }, 10_000);
      }
    } else {
      this.clearPollTimer();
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
  get visibleSegments(): ContextOccupancySegmentDto[] {
    if (this.occupancy === null) {
      return [];
    }
    const out: ContextOccupancySegmentDto[] = [];
    const list = this.occupancy.segments;
    for (let i = 0; i < list.length; i++) {
      const seg = list[i];
      if (seg.category !== 'free' && seg.tokens > 0) {
        out.push(seg);
      }
    }
    return out;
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
    const coreLevel = this.occupancy.level;
    if (coreLevel === 'normal' || coreLevel === 'warning' || coreLevel === 'critical') {
      return coreLevel;
    }
    // Fallback for older daemons: evaluate against RAW float percentage (69.9 -> normal, 89.5 -> warning).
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
          Text($r('app.string.context_occupancy_title'))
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
          $r(
            'app.string.context_occupancy_tokens_ratio',
            formatCompactTokens(this.occupancy.total_used_tokens),
            formatCompactTokens(this.occupancy.context_window_tokens)
          )
        )
          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
          .width('100%')

        if (this.visibleSegments.length > 0) {
          Column({ space: 4 }) {
            ForEach(
              this.visibleSegments,
              (seg: ContextOccupancySegmentDto) => {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text(resolveOccupancySegmentLabel(seg))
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
            this.store.compactContextBusy
              ? $r('app.string.context_occupancy_compacting')
              : $r('app.string.context_occupancy_compact_now'),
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
            this.store.compactContextBusy
              ? $r('app.string.context_occupancy_compacting')
              : $r('app.string.context_occupancy_compact'),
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
      .accessibilityText($r('app.string.a11y_context_occupancy', this.roundedPercent))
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
