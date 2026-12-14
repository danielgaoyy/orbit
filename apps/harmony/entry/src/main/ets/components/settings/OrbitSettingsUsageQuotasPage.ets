import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  HostCardDto,
  ProviderQuotaDto,
  UsageInsightsSnapshotDto,
  isHostConnectionOnline
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitTextCaption,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitSectionHeader,
  OrbitSpinner
} from '../common/OrbitCommonControls';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import { formatCompactSidebarHostLabel } from '../shell/TopBarDisplayModel';
import {
  OrbitSettingsRequestGuard,
  resolveSettingsDetailSafeLeftVp
} from './OrbitSettingsNavModel';
import {
  MobilePartitionedQuotasVm,
  MobileProviderQuotaVm,
  MobileQuotaErrorCategory,
  MobileQuotaErrorVm,
  MobileQuotaWindowGroupVm,
  MobileQuotaWindowKind,
  MobileQuotaWindowVm,
  parseQuotaCountdownSpec,
  projectMobileQuotas
} from './OrbitSettingsUsageModel';

const QUOTA_FORECAST_LOOKBACK_DAYS: number = 7;

interface HostQuotaSectionVm {
  hostId: string;
  hostLabel: string;
  partitioned: MobilePartitionedQuotasVm;
  isFirstSection: boolean;
  renderSig: string;
}

function buildQuotaSectionRenderSig(partitioned: MobilePartitionedQuotasVm): string {
  const parts: string[] = [];
  for (let i = 0; i < partitioned.active.length; i += 1) {
    const p = partitioned.active[i];
    parts.push(`${p.key}:${p.windowGroups.length}:${p.accountLabel}:${p.creditsText}`);
    for (let gIdx = 0; gIdx < p.windowGroups.length; gIdx += 1) {
      const grp = p.windowGroups[gIdx];
      for (let j = 0; j < grp.windows.length; j += 1) {
        const w: MobileQuotaWindowVm = grp.windows[j];
        parts.push(
          `${w.key}=${w.remainingPercentRounded}:${w.isUnknown ? 1 : 0}:${w.countdownText}:${w.paceDurationText}:${w.paceLikelyExhaust ? 1 : 0}`
        );
      }
    }
  }
  for (let i = 0; i < partitioned.errors.length; i += 1) {
    const e = partitioned.errors[i];
    parts.push(`E:${e.key}:${e.errorCategory}`);
  }
  return parts.join('|');
}

@ComponentV2
export struct OrbitSettingsUsageQuotasPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  private readonly snapshotsByHost: Map<string, UsageInsightsSnapshotDto> = new Map<string, UsageInsightsSnapshotDto>();
  @Local private snapshotRevision: number = 0;
  @Local private loading: boolean = false;
  @Local private pullRefreshing: boolean = false;
  @Local private lastUpdatedTimeText: string = '';
  @Local private errorText: string = '';
  @Local private visibleEpoch: number = 1;

  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;
  private inFlightLoad: boolean = false;
  private lastKnownFleetCount: number = -1;

  @Computed
  get pairedHosts(): HostCardDto[] {
    const _rev = this.store.fleetStore.fleetRevision + this.store.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return [];
    }
    return this.store.hosts;
  }

  @Computed
  get hostQuotaSections(): HostQuotaSectionVm[] {
    const _rev = this.store.fleetStore.hostDetailRevision + this.snapshotRevision;
    if (_rev < 0) {
      return [];
    }
    const hosts = this.pairedHosts;
    const names: string[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      names.push(hosts[i].display_name);
    }
    const out: HostQuotaSectionVm[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      const h = hosts[i];
      const detail = this.store.hostDetailFor(h.host_id);
      const quotas: ProviderQuotaDto[] = detail !== null ? detail.quotas : [];
      const snap = this.snapshotsByHost.get(h.host_id) ?? null;
      const forecasts = snap !== null ? snap.forecasts : [];
      const partitioned = projectMobileQuotas(quotas, forecasts);
      if (partitioned.active.length === 0 && partitioned.errors.length === 0) {
        continue;
      }
      const compact = formatCompactSidebarHostLabel(h.display_name, names);
      out.push({
        hostId: h.host_id,
        hostLabel: compact.length > 0 ? compact : h.display_name,
        partitioned: partitioned,
        isFirstSection: out.length === 0,
        renderSig: buildQuotaSectionRenderSig(partitioned)
      });
    }
    return out;
  }

  @Computed
  get hasQuotaSection(): boolean {
    return this.hostQuotaSections.length > 0;
  }

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: 'usage:all_hosts',
        focusCooldownMs: 20_000,
        pollIntervalMs: 60_000,
        maxPollTicks: 6,
        shouldSkip: (): boolean => this.pairedHosts.length === 0 || this.inFlightLoad,
        onRevalidate: async (): Promise<void> => {
          await this.loadUsage(false);
        }
      });
    }
    return this.autoRevalidate;
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.lastKnownFleetCount = this.store.hosts.length;
    this.guard.setVisible(true);
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.inFlightLoad = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
    this.loading = false;
    this.pullRefreshing = false;
  }

  @Monitor('rootEpoch')
  onRootScopeChanged(_mon: IMonitor): void {
    if (this.pageMounted && this.pageVisible) {
      void this.ensureAutoRevalidate().trigger('focus');
    }
  }

  private async loadUsage(forceQuotaProbe: boolean = true): Promise<void> {
    if (!this.pageMounted || !this.pageVisible || this.inFlightLoad) {
      if (!this.pageMounted || !this.pageVisible) {
        this.loading = false;
      }
      return;
    }
    const hosts = this.pairedHosts;
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guard.beginLoad(
      'all_hosts',
      'usage_quotas',
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
    if (hosts.length === 0) {
      this.loading = false;
      this.snapshotsByHost.clear();
      this.snapshotRevision += 1;
      return;
    }
    this.inFlightLoad = true;
    this.loading = !this.hasQuotaSection;
    this.errorText = '';
    const tasks: Promise<void>[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      const hostCard = hosts[i];
      const target = hostCard.host_id;
      if (!isHostConnectionOnline(hostCard.connection_state)) {
        continue;
      }
      const existingDetail = this.store.hostDetailFor(target);
      const needsProbe =
        forceQuotaProbe || existingDetail === null || existingDetail.quotas.length === 0;
      if (needsProbe) {
        this.store.refreshQuotasForHostSilent(target);
      }
      const reloadTask: Promise<void> = this.store.fleetStore
        .reloadHostAsync(target)
        .then((): void => {})
        .catch((_err: Object): void => {});
      const forecastTask: Promise<void> = this.store
        .getUsageInsightsScoped(target, QUOTA_FORECAST_LOOKBACK_DAYS)
        .then((res): void => {
          if (
            this.pageMounted &&
            this.pageVisible &&
            capturedVisibleEpoch === this.visibleEpoch &&
            this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch) &&
            res.ok &&
            res.data !== null
          ) {
            this.snapshotsByHost.set(target, res.data);
            this.snapshotRevision += 1;
          }
        })
        .catch((_err: Object): void => {});
      tasks.push(reloadTask);
      tasks.push(forecastTask);
    }
    try {
      await Promise.all<void>(tasks);
    } finally {
      this.inFlightLoad = false;
    }
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    this.loading = false;
    this.pullRefreshing = false;
    const now = new Date();
    const hh = String(now.getHours()).padStart(2, '0');
    const mm = String(now.getMinutes()).padStart(2, '0');
    this.lastUpdatedTimeText = `${hh}:${mm}`;
    this.snapshotRevision += 1;
    this.autoRevalidate?.markFresh();
  }

  private formatCountdownResource(countdownText: string): ResourceStr {
    const spec = parseQuotaCountdownSpec(countdownText);
    if (spec.kind === 'soon') {
      return $r('app.string.telemetry_quota_resets_soon');
    }
    if (spec.kind === 'in') {
      return $r('app.string.telemetry_quota_resets_in', spec.duration);
    }
    return spec.duration;
  }

  private handlePullToRefresh(): void {
    if (this.inFlightLoad) {
      this.pullRefreshing = false;
      return;
    }
    this.store.triggerHapticPreset('selection');
    this.loadUsage(true).finally((): void => {
      this.pullRefreshing = false;
    });
  }

  private quotaSemanticColor(remainingPercent: number, isUnknown: boolean): ResourceColor {
    if (isUnknown) {
      return ORBIT_COLOR.fgMuted;
    }
    if (remainingPercent <= 10) {
      return ORBIT_COLOR.statusDanger;
    }
    if (remainingPercent <= 25) {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.fgPrimary;
  }

  private quotaBarColor(remainingPercent: number, isUnknown: boolean): ResourceColor {
    if (isUnknown) {
      return ORBIT_COLOR.fgMuted;
    }
    if (remainingPercent <= 10) {
      return ORBIT_COLOR.statusDanger;
    }
    if (remainingPercent <= 25) {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.fgSecondary;
  }

  private windowKindLabel(kind: MobileQuotaWindowKind, fallbackLabel: string): ResourceStr {
    if (kind === 'five_hour') {
      return $r('app.string.settings_usage_window_five_hour');
    }
    if (kind === 'weekly') {
      return $r('app.string.settings_usage_window_weekly');
    }
    if (kind === 'weekly_opus') {
      return $r('app.string.settings_usage_window_weekly_opus');
    }
    if (kind === 'rate_limit') {
      return $r('app.string.settings_usage_window_rate_limit');
    }
    return fallbackLabel;
  }

  private errorCategoryMessage(category: MobileQuotaErrorCategory): ResourceStr {
    if (category === 'auth_expired') {
      return $r('app.string.settings_usage_error_auth_expired');
    }
    if (category === 'rate_limited') {
      return $r('app.string.settings_usage_error_rate_limited');
    }
    if (category === 'timeout') {
      return $r('app.string.settings_usage_error_timeout');
    }
    if (category === 'busy') {
      return $r('app.string.settings_usage_error_busy');
    }
    if (category === 'unavailable') {
      return $r('app.string.settings_usage_error_unavailable');
    }
    return $r('app.string.settings_usage_error_generic');
  }

  @Builder
  private renderSlotBadge(isDefaultSlot: boolean, slotBadgeText: string) {
    Text(isDefaultSlot ? $r('app.string.settings_usage_default_slot') : slotBadgeText)
      .attributeModifier(orbitTextCaption(ORBIT_COLOR.fgMuted, FontWeight.Medium))
      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
      .maxLines(1)
      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
      .backgroundColor(ORBIT_COLOR.subtleSurface)
      .borderRadius(OrbitTokens.RADIUS_XS)
      .flexShrink(0)
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.pullRefreshing }) {
          List({ space: 0 }) {
            if (this.pairedHosts.length === 0) {
              ListItem() {
                Text($r('app.string.settings_no_host_selected'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .padding(OrbitTokens.SPACE_LG)
                  .width('100%')
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
              }
            } else {
              // Aggregated Live Subscription Quotas across all paired hosts
              ForEach(
                this.hostQuotaSections,
                (section: HostQuotaSectionVm): void => {
                  ListItem() {
                    OrbitSectionHeader({
                      title: this.pairedHosts.length > 1
                        ? section.hostLabel
                        : $r('app.string.settings_usage_live_quotas'),
                      isFirst: section.isFirstSection
                    })
                  }

                  ListItemGroup() {
                    Repeat<MobileProviderQuotaVm>(section.partitioned.active)
                      .each((qRi: RepeatItem<MobileProviderQuotaVm>): void => {
                        ListItem() {
                          Column({ space: OrbitTokens.SPACE_MD }) {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              OrbitProviderBrandIcon({ provider: qRi.item.provider, iconSize: 16 })
                              Text(qRi.item.providerLabel)
                                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .flexShrink(0)
                              if (qRi.item.showSlotBadge) {
                                this.renderSlotBadge(qRi.item.isDefaultSlot, qRi.item.slotBadgeText)
                              }
                              if (qRi.item.accountLabel.length > 0) {
                                Text(qRi.item.accountLabel)
                                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                  .maxLines(1)
                                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                                  .flexShrink(1)
                              }
                              Blank()
                              if (qRi.item.creditsText.length > 0) {
                                Text(qRi.item.creditsText)
                                  .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                                  .fontFeature('"tnum" 1')
                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                  .maxLines(1)
                                  .flexShrink(0)
                              }
                            }
                            .width('100%')
                            .alignItems(VerticalAlign.Center)
                            .accessibilityGroup(true)

                            if (qRi.item.windowGroups.length > 0) {
                              Column({ space: OrbitTokens.SPACE_MD }) {
                                Repeat<MobileQuotaWindowGroupVm>(qRi.item.windowGroups)
                                  .each((gRi: RepeatItem<MobileQuotaWindowGroupVm>): void => {
                                    Column({ space: OrbitTokens.SPACE_SM }) {
                                      if (gRi.item.groupHeading.length > 0) {
                                        Text(gRi.item.groupHeading)
                                          .attributeModifier(orbitTextCaption(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                          .maxLines(1)
                                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                                          .width('100%')
                                      }
                                      Repeat<MobileQuotaWindowVm>(gRi.item.windows)
                                        .each((wRi: RepeatItem<MobileQuotaWindowVm>): void => {
                                          Column({ space: 5 }) {
                                            Row({ space: OrbitTokens.SPACE_SM }) {
                                              Text(this.windowKindLabel(wRi.item.kind, wRi.item.fallbackLabel))
                                                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                                .layoutWeight(1)
                                                .maxLines(2)
                                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                              if (wRi.item.isUnknown) {
                                                Text('—')
                                                  .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                                  .flexShrink(0)
                                              } else {
                                                Text($r('app.string.settings_usage_left_pct', wRi.item.remainingPercentRounded))
                                                  .attributeModifier(
                                                    orbitTextMono(
                                                      this.quotaSemanticColor(wRi.item.remainingPercent, false),
                                                      FontWeight.Medium
                                                    )
                                                  )
                                                  .fontFeature('"tnum" 1')
                                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                                  .maxLines(1)
                                                  .flexShrink(0)
                                              }
                                            }
                                            .width('100%')
                                            .alignItems(VerticalAlign.Center)

                                            Progress({
                                              value: wRi.item.remainingPercentClamped,
                                              total: 100,
                                              type: ProgressType.Linear
                                            })
                                              .width('100%')
                                              .color(this.quotaBarColor(wRi.item.remainingPercent, wRi.item.isUnknown))
                                              .backgroundColor(ORBIT_COLOR.subtleSurface)
                                              .style({
                                                strokeWidth: 4,
                                                enableSmoothEffect: !this.store.shellStore.reducedMotion
                                              })

                                            if (
                                              wRi.item.countdownText.length > 0 ||
                                              wRi.item.paceDurationText.length > 0
                                            ) {
                                              Row({ space: OrbitTokens.SPACE_XS }) {
                                                if (wRi.item.countdownText.length > 0) {
                                                  Text(this.formatCountdownResource(wRi.item.countdownText))
                                                    .attributeModifier(orbitTextCaption(ORBIT_COLOR.fgMuted))
                                                    .fontFeature('"tnum" 1')
                                                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                                    .maxLines(1)
                                                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                                                    .constraintSize({ minWidth: 0 })
                                                    .flexShrink(1)
                                                }
                                                if (
                                                  wRi.item.countdownText.length > 0 &&
                                                  wRi.item.paceDurationText.length > 0
                                                ) {
                                                  Text('·')
                                                    .attributeModifier(orbitTextCaption(ORBIT_COLOR.fgMuted))
                                                    .flexShrink(0)
                                                }
                                                if (wRi.item.paceDurationText.length > 0) {
                                                  if (wRi.item.paceLikelyExhaust) {
                                                    Row()
                                                      .width(6)
                                                      .height(6)
                                                      .borderRadius(3)
                                                      .backgroundColor(ORBIT_COLOR.statusWarning)
                                                      .flexShrink(0)
                                                  }
                                                  Text($r('app.string.settings_usage_pace', wRi.item.paceDurationText))
                                                    .attributeModifier(
                                                      orbitTextCaption(
                                                        wRi.item.paceLikelyExhaust
                                                          ? ORBIT_COLOR.statusWarning
                                                          : ORBIT_COLOR.fgMuted,
                                                        wRi.item.paceLikelyExhaust ? FontWeight.Medium : FontWeight.Regular
                                                      )
                                                    )
                                                    .fontFeature('"tnum" 1')
                                                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                                    .maxLines(1)
                                                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                                                    .constraintSize({ minWidth: 0 })
                                                    .layoutWeight(1)
                                                }
                                              }
                                              .width('100%')
                                              .justifyContent(FlexAlign.Start)
                                              .alignItems(VerticalAlign.Center)
                                              .clip(true)
                                            }
                                          }
                                          .width('100%')
                                          .accessibilityGroup(true)
                                        })
                                        .key((win: MobileQuotaWindowVm): string => `${section.hostId}_${win.key}`)
                                    }
                                    .width('100%')
                                  })
                                  .key((grp: MobileQuotaWindowGroupVm): string => `${section.hostId}_${grp.key}`)
                              }
                              .width('100%')
                            }
                          }
                          .width('100%')
                          .padding(OrbitTokens.SPACE_LG)
                        }
                      })
                      .key((q: MobileProviderQuotaVm): string => `${section.hostId}_${q.key}`)

                    Repeat<MobileQuotaErrorVm>(section.partitioned.errors)
                      .each((eRi: RepeatItem<MobileQuotaErrorVm>): void => {
                        ListItem() {
                          Column({ space: OrbitTokens.SPACE_XS }) {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              OrbitProviderBrandIcon({ provider: eRi.item.provider, iconSize: 16 })
                              Text(eRi.item.providerLabel)
                                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .flexShrink(0)
                              if (eRi.item.showSlotBadge) {
                                this.renderSlotBadge(eRi.item.isDefaultSlot, eRi.item.slotBadgeText)
                              }
                              if (eRi.item.accountLabel.length > 0) {
                                Text(eRi.item.accountLabel)
                                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                  .maxLines(1)
                                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                                  .flexShrink(1)
                              }
                            }
                            .width('100%')
                            .alignItems(VerticalAlign.Center)

                            Text(this.errorCategoryMessage(eRi.item.errorCategory))
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .width('100%')
                          }
                          .width('100%')
                          .padding(OrbitTokens.SPACE_LG)
                          .accessibilityGroup(true)
                        }
                      })
                      .key((e: MobileQuotaErrorVm): string => `${section.hostId}_${e.key}`)
                  }
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
                  .clip(true)
                  .divider({
                    strokeWidth: OrbitTokens.HAIRLINE,
                    color: ORBIT_COLOR.hairline,
                    startMargin: OrbitTokens.SPACE_LG,
                    endMargin: OrbitTokens.SPACE_LG
                  })
                },
                (section: HostQuotaSectionVm): string =>
                  `hq_${section.hostId}_${section.isFirstSection ? 1 : 0}_${section.renderSig}`
              )

              if (this.loading && !this.hasQuotaSection) {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                    Text($r('app.string.common_loading'))
                      .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
                }
              }

              if (!this.hasQuotaSection && !this.loading) {
                ListItem() {
                  Text($r('app.string.settings_usage_no_quotas'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .width('100%')
                    .padding(OrbitTokens.SPACE_LG)
                    .backgroundColor(ORBIT_COLOR.listCard)
                    .borderRadius(OrbitTokens.RADIUS_LG)
                }
              }

              if (this.hasQuotaSection && this.lastUpdatedTimeText.length > 0) {
                ListItem() {
                  Text($r('app.string.settings_usage_updated_at', this.lastUpdatedTimeText))
                    .attributeModifier(orbitTextCaption(ORBIT_COLOR.fgMuted))
                    .fontFeature('"tnum" 1')
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .textAlign(TextAlign.Center)
                    .width('100%')
                    .padding({ top: OrbitTokens.SPACE_MD, bottom: OrbitTokens.SPACE_XS })
                }
              }
            }
          }
          .width('100%')
          .height('100%')
          .padding({
            left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
            right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
            top: OrbitTokens.SPACE_XS,
            bottom: 0
          })
          .contentEndOffset(Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp))
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        }
        .pullToRefresh(true)
        .refreshOffset(64)
        .onRefreshing((): void => {
          this.handlePullToRefresh();
        })
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .layoutWeight(1)
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_usage_quotas'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown(() => {
      const wasHidden = this.hasHiddenSinceAppear || !this.pageVisible || !this.guard.isVisible;
      this.hasHiddenSinceAppear = false;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.guard.setVisible(true);
      }
      this.ensureAutoRevalidate().setVisible(true);
    })
    .onHidden(() => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.autoRevalidate?.setVisible(false);
      this.loading = false;
      this.pullRefreshing = false;
    })
  }
}
