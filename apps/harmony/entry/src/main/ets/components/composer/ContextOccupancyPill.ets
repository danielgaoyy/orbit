import {
  ContextOccupancyBreakdownDto,
  ContextOccupancySegmentDto,
  isHostConnectionOnline
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitThemePalette,
  OrbitTokens,
  orbitButtonSubhead,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSheetTitle,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitSheetHeader, OrbitSpinner } from '../common/OrbitCommonControls';
import {
  ContextOccupancyLevel,
  resolveContextOccupancyLevel
} from './ComposerDispatchLogic';

export function formatCompactTokens(tokens: number): string {
  if (!Number.isFinite(tokens) || tokens <= 0) {
    return '0';
  }
  if (tokens >= 1_000_000) {
    return `${(tokens / 1_000_000).toFixed(1)}M`;
  }
  if (tokens >= 1_000) {
    return `${(tokens / 1_000).toFixed(1)}k`;
  }
  return `${Math.round(tokens)}`;
}

export function resolveOccupancySegmentLabel(seg: ContextOccupancySegmentDto): ResourceStr {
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
      return seg.label.trim().length > 0 ? seg.label : seg.category;
  }
}

export function resolveOccupancySegmentOpacity(category: string): number {
  switch (category) {
    case 'system_tools':
    case 'instructions':
      return 0.82;
    case 'rules':
      return 0.68;
    case 'skills':
      return 0.54;
    case 'history':
      return 0.44;
    case 'tool_outputs':
      return 0.30;
    case 'reasoning':
      return 0.20;
    case 'free':
      return 0.12;
    default:
      return 0.34;
  }
}

export function resolveActiveContextOccupancy(
  store: OrbitHarmonyStore,
  expectedHostId?: string,
  expectedAgentId?: string
): ContextOccupancyBreakdownDto | null {
  if (store.isNewSessionDraft) {
    return null;
  }
  const targetHostId =
    expectedHostId !== undefined && expectedHostId.length > 0
      ? expectedHostId
      : store.selectedHostId;
  const targetAgentId =
    expectedAgentId !== undefined && expectedAgentId.length > 0
      ? expectedAgentId
      : store.selectedAgentId;
  if (targetHostId.length === 0 || targetAgentId.length === 0) {
    return null;
  }
  const occ = store.contextOccupancy;
  if (
    occ === null ||
    occ.context_window_tokens <= 0 ||
    store.contextOccupancyHostId !== targetHostId ||
    store.contextOccupancyAgentId !== targetAgentId
  ) {
    return null;
  }
  return occ;
}

export function resolveOccupancyPercent(occ: ContextOccupancyBreakdownDto | null): number {
  if (occ === null || !Number.isFinite(occ.occupancy_percent)) {
    return 0;
  }
  return Math.max(0, Math.min(100, Math.round(occ.occupancy_percent)));
}

export function resolveOccupancyLevel(
  occ: ContextOccupancyBreakdownDto | null
): ContextOccupancyLevel {
  if (occ === null) {
    return 'normal';
  }
  const coreLevel = occ.level;
  if (coreLevel === 'normal' || coreLevel === 'warning' || coreLevel === 'critical') {
    return coreLevel;
  }
  // Fallback for older daemons: evaluate against RAW float percentage (69.9 -> normal, 89.5 -> warning).
  return resolveContextOccupancyLevel(occ.occupancy_percent);
}

export function resolveOccupancyVisibleSegments(
  occ: ContextOccupancyBreakdownDto | null
): ContextOccupancySegmentDto[] {
  if (occ === null) {
    return [];
  }
  const out: ContextOccupancySegmentDto[] = [];
  const list = occ.segments;
  for (let i = 0; i < list.length; i++) {
    const seg = list[i];
    if (seg.category !== 'free' && seg.tokens > 0) {
      out.push(seg);
    }
  }
  return out;
}

export function resolveOccupancyFreeTokens(occ: ContextOccupancyBreakdownDto | null): number {
  if (occ === null || occ.context_window_tokens <= 0) {
    return 0;
  }
  return Math.max(0, occ.context_window_tokens - occ.total_used_tokens);
}

export function resolveOccupancyToneColor(
  level: ContextOccupancyLevel,
  palette: OrbitThemePalette
): ResourceColor {
  if (level === 'critical') {
    return palette.statusDanger;
  }
  if (level === 'warning') {
    return palette.statusWarning;
  }
  return palette.fgSecondary;
}

export function resolveCompactActionLabel(
  occ: ContextOccupancyBreakdownDto | null,
  busy: boolean
): Resource {
  if (busy) {
    return $r('app.string.context_occupancy_compacting');
  }
  if (resolveOccupancyLevel(occ) === 'critical') {
    return $r('app.string.context_occupancy_compact_now');
  }
  return $r('app.string.context_occupancy_compact');
}

export function resolveCompactActionIconColor(
  occ: ContextOccupancyBreakdownDto | null,
  palette: OrbitThemePalette
): ResourceColor {
  const level = resolveOccupancyLevel(occ);
  if (level === 'critical') {
    return palette.statusDanger;
  }
  if (level === 'warning') {
    return palette.statusWarning;
  }
  return palette.iconPrimary;
}

export function resolveCompactActionLabelColor(
  occ: ContextOccupancyBreakdownDto | null,
  palette: OrbitThemePalette
): ResourceColor {
  if (resolveOccupancyLevel(occ) === 'critical') {
    return palette.statusDanger;
  }
  return palette.fgPrimary;
}

/**
 * Quiet, zero-polling HarmonyOS 7 native telemetry header for conversation menus (`•••` / Title menu).
 * Reads `OrbitHarmonyStore`'s event-driven `@Trace contextOccupancy` directly; callers trigger an
 * on-demand `store.refreshContextOccupancy()` only when opening the host menu.
 */
@ComponentV2
export struct ContextOccupancyMenuSection {
  @Param showChevron: boolean = true;
  @Param showBreakdownInline: boolean = false;

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  @Computed
  get occupancy(): ContextOccupancyBreakdownDto | null {
    return resolveActiveContextOccupancy(this.store);
  }

  @Computed
  get roundedPercent(): number {
    return resolveOccupancyPercent(this.occupancy);
  }

  @Computed
  get occupancyLevel(): ContextOccupancyLevel {
    return resolveOccupancyLevel(this.occupancy);
  }

  @Computed
  get barColor(): ResourceColor {
    return resolveOccupancyToneColor(this.occupancyLevel, ORBIT_COLOR);
  }

  @Computed
  get percentTextColor(): ResourceColor {
    if (this.occupancyLevel === 'critical') {
      return ORBIT_COLOR.statusDanger;
    }
    if (this.occupancyLevel === 'warning') {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.fgMuted;
  }

  @Computed
  get visibleSegments(): ContextOccupancySegmentDto[] {
    if (!this.showBreakdownInline) {
      return [];
    }
    return resolveOccupancyVisibleSegments(this.occupancy);
  }

  build() {
    if (this.occupancy !== null) {
      Column({ space: 6 }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          if (this.occupancyLevel === 'critical') {
            SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
              .fontSize(13)
              .minFontScale(1)
              .maxFontScale(1)
              .fontWeight(FontWeight.Medium)
              .fontColor([ORBIT_COLOR.statusDanger])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
          }

          Text($r('app.string.context_occupancy_title'))
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (this.store.contextOccupancyBusy) {
            OrbitSpinner({
              spinnerSize: 11,
              tone: 'muted'
            })
          }

          Text(`${this.roundedPercent}%`)
            .attributeModifier(
              orbitTextMono(
                this.percentTextColor,
                this.occupancyLevel === 'normal' ? FontWeight.Medium : FontWeight.Bold
              )
            )
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .flexShrink(0)

          if (this.showChevron) {
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(12)
              .minFontScale(1)
              .maxFontScale(1)
              .fontWeight(FontWeight.Medium)
              .fontColor([ORBIT_COLOR.fgFaint])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Progress({
          value: this.roundedPercent,
          total: 100,
          type: ProgressType.Linear
        })
          .width('100%')
          .color(this.barColor)
          .backgroundColor(ORBIT_COLOR.hairline)
          .style({
            strokeWidth: 4,
            enableSmoothEffect: !this.store.shellStore.reducedMotion
          })

        Row({ space: OrbitTokens.SPACE_SM }) {
          Text(
            $r(
              'app.string.context_occupancy_tokens_ratio',
              formatCompactTokens(this.occupancy.total_used_tokens),
              formatCompactTokens(this.occupancy.context_window_tokens)
            )
          )
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (this.store.contextOccupancyStale) {
            Text($r('app.string.context_occupancy_stale'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .flexShrink(0)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.showBreakdownInline && this.visibleSegments.length > 0) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            Repeat<ContextOccupancySegmentDto>(this.visibleSegments)
              .each((ri: RepeatItem<ContextOccupancySegmentDto>) => {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Row()
                    .width(6)
                    .height(6)
                    .borderRadius(3)
                    .backgroundColor(this.barColor)
                    .opacity(resolveOccupancySegmentOpacity(ri.item.category))
                    .flexShrink(0)

                  Text(resolveOccupancySegmentLabel(ri.item))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)

                  Text(`${formatCompactTokens(ri.item.tokens)} (${Math.round(ri.item.percent)}%)`)
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                    .fontFeature('"tnum" 1')
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .flexShrink(0)
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)
              })
              .key((seg: ContextOccupancySegmentDto, idx: number): string =>
                `occ_menu_${idx}_${seg.category}_${seg.label}`
              )
          }
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_XS })
        }
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.MENU_TELEMETRY_PAD_Y,
        bottom: OrbitTokens.MENU_TELEMETRY_PAD_Y
      })
      .alignItems(HorizontalAlign.Start)
      .accessibilityGroup(true)
      .accessibilityText($r('app.string.a11y_context_occupancy', this.roundedPercent))
    } else if (this.store.contextOccupancyBusy) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        OrbitSpinner({
          spinnerSize: 12,
          tone: 'muted'
        })
        Text($r('app.string.context_occupancy_loading'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.MENU_TELEMETRY_PAD_Y,
        bottom: OrbitTokens.MENU_TELEMETRY_PAD_Y
      })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityText($r('app.string.context_occupancy_loading'))
    } else if (
      !this.store.isNewSessionDraft &&
      this.store.selectedHostId.length > 0 &&
      this.store.selectedAgentId.length > 0
    ) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        Text($r('app.string.context_occupancy_unavailable'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (this.showChevron) {
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(12)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Medium)
            .fontColor([ORBIT_COLOR.fgFaint])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
        }
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.MENU_TELEMETRY_PAD_Y,
        bottom: OrbitTokens.MENU_TELEMETRY_PAD_Y
      })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityText($r('app.string.context_occupancy_unavailable'))
    }
  }
}

/**
 * Native HarmonyOS 7 bottom sheet (`OrbitModalContentRouter` single-modal host) displaying exact
 * context window usage, linear gauge, tonal category segment breakdown, remaining free space, and
 * one-tap manual `/compact`. Refreshes strictly on-demand when opened (zero polling timers).
 */
@ComponentV2
export struct ContextOccupancyDetailSheet {
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Event onClose: () => void = () => {};

  private isAlive: boolean = true;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.isAlive = true;
    if (this.matchesSelectedSession) {
      void this.store.refreshContextOccupancy();
    }
  }

  aboutToDisappear(): void {
    this.isAlive = false;
  }

  private get effectiveHostId(): string {
    return this.hostId.length > 0 ? this.hostId : this.store.selectedHostId;
  }

  private get effectiveAgentId(): string {
    return this.agentId.length > 0 ? this.agentId : this.store.selectedAgentId;
  }

  @Computed
  get matchesSelectedSession(): boolean {
    const hid = this.effectiveHostId;
    const aid = this.effectiveAgentId;
    return (
      !this.store.isNewSessionDraft &&
      hid.length > 0 &&
      aid.length > 0 &&
      hid === this.store.selectedHostId &&
      aid === this.store.selectedAgentId
    );
  }

  @Computed
  get occupancy(): ContextOccupancyBreakdownDto | null {
    return resolveActiveContextOccupancy(
      this.store,
      this.effectiveHostId,
      this.effectiveAgentId
    );
  }

  @Computed
  get roundedPercent(): number {
    return resolveOccupancyPercent(this.occupancy);
  }

  @Computed
  get occupancyLevel(): ContextOccupancyLevel {
    return resolveOccupancyLevel(this.occupancy);
  }

  @Computed
  get barColor(): ResourceColor {
    return resolveOccupancyToneColor(this.occupancyLevel, ORBIT_COLOR);
  }

  @Computed
  get heroPercentColor(): ResourceColor {
    if (this.occupancyLevel === 'critical') {
      return ORBIT_COLOR.statusDanger;
    }
    if (this.occupancyLevel === 'warning') {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.fgPrimary;
  }

  @Computed
  get visibleSegments(): ContextOccupancySegmentDto[] {
    return resolveOccupancyVisibleSegments(this.occupancy);
  }

  @Computed
  get freeTokens(): number {
    return resolveOccupancyFreeTokens(this.occupancy);
  }

  @Computed
  get freePercent(): number {
    return Math.max(0, 100 - this.roundedPercent);
  }

  @Computed
  get isConnectionHealthy(): boolean {
    if (this.store.isNetworkOffline) {
      return false;
    }
    const targetHostId = this.effectiveHostId;
    if (targetHostId.length === 0) {
      return false;
    }
    const rev = this.store.fleetStore.hostDetailRevision;
    if (rev < 0) {
      return false;
    }
    const detail = this.store.currentHostDetail;
    if (detail !== null && detail.host.host_id === targetHostId) {
      return isHostConnectionOnline(detail.host.connection_state);
    }
    const hosts = this.store.hosts;
    for (let i = 0; i < hosts.length; i++) {
      if (hosts[i].host_id === targetHostId) {
        return isHostConnectionOnline(hosts[i].connection_state);
      }
    }
    return false;
  }

  @Computed
  get canTriggerCompact(): boolean {
    return (
      !this.store.compactContextBusy &&
      this.matchesSelectedSession &&
      this.isConnectionHealthy
    );
  }

  @Computed
  get sheetSubtitle(): string {
    if (this.occupancy !== null && this.occupancy.model.trim().length > 0) {
      return this.occupancy.model.trim();
    }
    return '';
  }

  private compactButtonFg(): ResourceColor {
    if (this.occupancyLevel === 'critical') {
      return ORBIT_COLOR.onAccent;
    }
    if (this.occupancyLevel === 'warning') {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.fgPrimary;
  }

  private compactButtonBg(): ResourceColor {
    if (this.occupancyLevel === 'critical') {
      return ORBIT_COLOR.statusDanger;
    }
    if (this.occupancyLevel === 'warning') {
      return ORBIT_COLOR.statusWarningSoft;
    }
    return ORBIT_COLOR.listCard;
  }

  private triggerCompact(): void {
    const targetHostId = this.effectiveHostId;
    const targetAgentId = this.effectiveAgentId;
    if (
      targetHostId.length === 0 ||
      targetAgentId.length === 0 ||
      !this.canTriggerCompact
    ) {
      return;
    }
    void this.store.compactActiveAgentContext(targetHostId, targetAgentId).then((ok: boolean): void => {
      if (ok && this.isAlive) {
        this.onClose();
      }
    });
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.context_occupancy_title'),
        subtitle: this.sheetSubtitle,
        subtitleMono: true,
        onClose: () => {
          this.onClose();
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.occupancy !== null) {
            // Hero Occupancy Summary Card
            Column({ space: OrbitTokens.SPACE_MD }) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  if (this.occupancyLevel === 'critical') {
                    SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
                      .fontSize(15)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontWeight(FontWeight.Medium)
                      .fontColor([ORBIT_COLOR.statusDanger])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .flexShrink(0)
                  }

                  Text(`${this.roundedPercent}%`)
                    .attributeModifier(orbitTextSheetTitle(this.heroPercentColor, FontWeight.Bold))
                    .fontFamily(OrbitTokens.FAMILY_MONO)
                    .fontFeature('"tnum" 1')
                    .maxLines(1)

                  if (this.store.contextOccupancyBusy) {
                    OrbitSpinner({
                      spinnerSize: 12,
                      tone: 'muted'
                    })
                  }
                }
                .alignItems(VerticalAlign.Center)
                .layoutWeight(1)

                Column({ space: 2 }) {
                  Text(
                    $r(
                      'app.string.context_occupancy_tokens_ratio',
                      formatCompactTokens(this.occupancy.total_used_tokens),
                      formatCompactTokens(this.occupancy.context_window_tokens)
                    )
                  )
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                    .fontFeature('"tnum" 1')
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                  if (this.store.contextOccupancyStale) {
                    Text($r('app.string.context_occupancy_stale'))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                  }
                }
                .alignItems(HorizontalAlign.End)
                .flexShrink(0)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Progress({
                value: this.roundedPercent,
                total: 100,
                type: ProgressType.Linear
              })
                .width('100%')
                .color(this.barColor)
                .backgroundColor(ORBIT_COLOR.hairline)
                .style({
                  strokeWidth: 6,
                  enableSmoothEffect: !this.store.shellStore.reducedMotion
                })
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .accessibilityGroup(true)
            .accessibilityText($r('app.string.a11y_context_occupancy', this.roundedPercent))

            // Category Segment Breakdown Card
            if (this.visibleSegments.length > 0 || this.freeTokens > 0) {
              Column({ space: OrbitTokens.SPACE_MD }) {
                Repeat<ContextOccupancySegmentDto>(this.visibleSegments)
                  .each((ri: RepeatItem<ContextOccupancySegmentDto>) => {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Row()
                        .width(OrbitTokens.DOT_SIZE_LG)
                        .height(OrbitTokens.DOT_SIZE_LG)
                        .borderRadius(OrbitTokens.DOT_SIZE_LG / 2)
                        .backgroundColor(this.barColor)
                        .opacity(resolveOccupancySegmentOpacity(ri.item.category))
                        .flexShrink(0)

                      Text(resolveOccupancySegmentLabel(ri.item))
                        .attributeModifier(
                          orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Normal)
                        )
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)

                      Text(`${formatCompactTokens(ri.item.tokens)} (${Math.round(ri.item.percent)}%)`)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                        .fontFeature('"tnum" 1')
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .flexShrink(0)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  })
                  .key((seg: ContextOccupancySegmentDto, idx: number): string =>
                    `occ_${idx}_${seg.category}_${seg.label}`
                  )

                if (this.freeTokens > 0) {
                  if (this.visibleSegments.length > 0) {
                    Divider()
                      .strokeWidth(OrbitTokens.HAIRLINE)
                      .color(ORBIT_COLOR.hairline)
                      .width('100%')
                  }

                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row()
                      .width(OrbitTokens.DOT_SIZE_LG)
                      .height(OrbitTokens.DOT_SIZE_LG)
                      .borderRadius(OrbitTokens.DOT_SIZE_LG / 2)
                      .backgroundColor(ORBIT_COLOR.hairline)
                      .border({
                        width: OrbitTokens.HAIRLINE,
                        color: ORBIT_COLOR.borderDefault
                      })
                      .flexShrink(0)

                    Text($r('app.string.context_seg_free'))
                      .attributeModifier(
                        orbitTextSubhead(ORBIT_COLOR.fgSecondary, FontWeight.Normal)
                      )
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)

                    Text(`${formatCompactTokens(this.freeTokens)} (${this.freePercent}%)`)
                      .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                      .fontFeature('"tnum" 1')
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .flexShrink(0)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.store.contextOccupancyBusy) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              OrbitSpinner({
                spinnerSize: 20,
                tone: 'secondary'
              })
              Text($r('app.string.common_loading'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxLines(1)
            }
            .width('100%')
            .padding({ top: OrbitTokens.SPACE_XL, bottom: OrbitTokens.SPACE_XL })
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          } else {
            Column({ space: OrbitTokens.SPACE_MD }) {
              Text($r('app.string.context_occupancy_error_hint'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .textAlign(TextAlign.Center)
                .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
              Button($r('app.string.common_retry'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .enabled(this.matchesSelectedSession)
                .onClick((): void => {
                  this.store.triggerHapticPreset('selection');
                  void this.store.refreshContextOccupancy();
                })
            }
            .width('100%')
            .padding({ top: OrbitTokens.SPACE_XL, bottom: OrbitTokens.SPACE_XL })
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_MD,
          bottom: OrbitTokens.SPACE_MD
        })
      }
      .align(Alignment.TopStart)
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)

      // Pinned manual Compact CTA (always available for active sessions; emphasized at warning/critical)
      Column() {
        Button(
          resolveCompactActionLabel(this.occupancy, this.store.compactContextBusy),
          { type: ButtonType.Capsule, stateEffect: true }
        )
          .attributeModifier(
            orbitButtonSubhead(this.compactButtonFg(), this.compactButtonBg())
          )
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HEADER_MENU_ITEM_HEIGHT })
          .padding({
            left: OrbitTokens.SPACE_LG,
            right: OrbitTokens.SPACE_LG,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .border({
            width: this.occupancyLevel === 'critical' ? 0 : OrbitTokens.HAIRLINE,
            color:
              this.occupancyLevel === 'critical'
                ? Color.Transparent
                : ORBIT_COLOR.hairline
          })
          .enabled(this.canTriggerCompact)
          .opacity(this.canTriggerCompact ? 1 : 0.55)
          .onClick((): void => {
            this.triggerCompact();
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
  }
}
