import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ProviderQuotaDto,
  UsageInsightsSnapshotDto
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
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
import {
  ORBIT_USAGE_PERIOD_DAYS,
  OrbitPullRefreshController,
  OrbitSettingsControlBinding,
  OrbitSettingsRequestGuard,
  createSettingsControlBinding,
  isSettingsControlBindingActive,
  resolveSettingsDetailSafeLeftVp,
  settleSettingsPullRefreshWork
} from './OrbitSettingsNavModel';
import {
  MobilePartitionedQuotasVm,
  MobileProviderQuotaVm,
  MobileQuotaErrorCategory,
  MobileQuotaErrorVm,
  MobileQuotaWindowGroupVm,
  MobileQuotaWindowKind,
  MobileQuotaWindowVm,
  MobileSpendOverviewVm,
  MobileUsageBreakdownKind,
  MobileUsageBreakdownRowVm,
  buildMobileBreakdownRows,
  buildMobileSpendOverview,
  projectMobileQuotas
} from './OrbitSettingsUsageModel';

const DEFAULT_VISIBLE_BREAKDOWN_ROWS: number = 5;

@ComponentV2
export struct OrbitSettingsUsageQuotasPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private selectedDays: number = 7;
  @Local private breakdownKind: MobileUsageBreakdownKind = 'provider';
  @Local private breakdownExpanded: boolean = false;
  @Local private snapshot: UsageInsightsSnapshotDto | null = null;
  @Local private loading: boolean = false;
  @Local private isRefreshing: boolean = false;
  @Local private errorText: string = '';
  @Local private visibleEpoch: number = 1;
  @Local private periodItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.settings_usage_7d') },
    { text: $r('app.string.settings_usage_30d') }
  ]);
  @Local private breakdownItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.settings_usage_breakdown_provider') },
    { text: $r('app.string.settings_usage_breakdown_model') },
    { text: $r('app.string.settings_usage_breakdown_project') }
  ]);

  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  @Computed
  get periodIndex(): number {
    return this.selectedDays === 30 ? 1 : 0;
  }

  @Computed
  get breakdownIndex(): number {
    if (this.breakdownKind === 'model') {
      return 1;
    }
    if (this.breakdownKind === 'project') {
      return 2;
    }
    return 0;
  }

  @Computed
  get quotas(): ProviderQuotaDto[] {
    const _rev = this.store.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return [];
    }
    const target = this.resolvedHostId();
    const detail = target.length > 0 ? this.store.hostDetailFor(target) : null;
    return detail !== null ? detail.quotas : [];
  }

  @Computed
  get partitionedQuotas(): MobilePartitionedQuotasVm {
    const forecasts = this.snapshot !== null ? this.snapshot.forecasts : [];
    return projectMobileQuotas(this.quotas, forecasts);
  }

  @Computed
  get hasQuotaSection(): boolean {
    const p = this.partitionedQuotas;
    return p.active.length > 0 || p.errors.length > 0;
  }

  @Computed
  get spendOverviewVm(): MobileSpendOverviewVm | null {
    return buildMobileSpendOverview(this.snapshot, this.selectedDays);
  }

  @Computed
  get hasAnyBreakdownData(): boolean {
    const snap = this.snapshot;
    return snap !== null && (snap.by_model.length > 0 || snap.by_project.length > 0);
  }

  @Computed
  get allBreakdownRows(): MobileUsageBreakdownRowVm[] {
    return buildMobileBreakdownRows(this.snapshot, this.breakdownKind);
  }

  @Computed
  get visibleBreakdownRows(): MobileUsageBreakdownRowVm[] {
    const rows = this.allBreakdownRows;
    if (this.breakdownExpanded || rows.length <= DEFAULT_VISIBLE_BREAKDOWN_ROWS) {
      return rows;
    }
    return rows.slice(0, DEFAULT_VISIBLE_BREAKDOWN_ROWS);
  }

  @Computed
  get hiddenBreakdownCount(): number {
    return Math.max(0, this.allBreakdownRows.length - DEFAULT_VISIBLE_BREAKDOWN_ROWS);
  }

  @Computed
  get usagePeriodBindings(): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.resolvedHostId(),
        this.store.hostSelectionEpoch,
        this.rootEpoch,
        this.visibleEpoch,
        'usage_period'
      )
    ];
  }

  @Computed
  get breakdownBindings(): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.resolvedHostId(),
        this.store.hostSelectionEpoch,
        this.rootEpoch,
        this.visibleEpoch,
        'usage_breakdown'
      )
    ];
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guard.setVisible(true);
    void this.loadUsage();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.pullRefreshCtrl.unmount();
    this.loading = false;
    this.isRefreshing = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guard.invalidate(this.resolvedHostId(), `usage_${this.selectedDays}`);
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.snapshot = null;
    this.breakdownExpanded = false;
    this.errorText = '';
    this.loading = false;
    if (this.pageMounted && this.pageVisible) {
      void this.loadUsage();
    }
  }

  private async loadUsage(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loading = false;
      return;
    }
    const target = this.resolvedHostId();
    const days = this.selectedDays;
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guard.beginLoad(
      target,
      `usage_${days}`,
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
    if (target.length === 0) {
      this.loading = false;
      this.snapshot = null;
      return;
    }
    this.loading = true;
    this.errorText = '';
    this.store.refreshQuotasForHostSilent(target);
    const usagePromise = this.store.getUsageInsightsScoped(target, days);
    const hostReload: Promise<void> = this.store.fleetStore
      .reloadHostAsync(target)
      .then((): void => {})
      .catch((_err: Object): void => {});
    const res = await usagePromise;
    await hostReload;
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    this.loading = false;
    if (res.ok && res.data !== null) {
      this.snapshot = res.data;
      this.errorText = '';
    } else {
      this.errorText = res.errorDetail;
    }
  }

  private handlePullRefresh(): void {
    const scope = `${this.resolvedHostId()}::usage_${this.selectedDays}::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.loadUsage();
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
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

  private isUsageControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      binding.scopeKey
    );
  }

  private selectUsagePeriod(binding: OrbitSettingsControlBinding, idx: number): void {
    if (!this.isUsageControlActive(binding)) {
      return;
    }
    if (idx >= 0 && idx < ORBIT_USAGE_PERIOD_DAYS.length) {
      const nextDays = ORBIT_USAGE_PERIOD_DAYS[idx];
      if (nextDays !== this.selectedDays) {
        this.selectedDays = nextDays;
        this.snapshot = null;
        this.breakdownExpanded = false;
        this.errorText = '';
        this.store.triggerHapticPreset('selection');
        void this.loadUsage();
      }
    }
  }

  private selectBreakdownKind(binding: OrbitSettingsControlBinding, idx: number): void {
    if (!this.isUsageControlActive(binding)) {
      return;
    }
    const nextKind: MobileUsageBreakdownKind =
      idx === 1 ? 'model' : (idx === 2 ? 'project' : 'provider');
    if (nextKind !== this.breakdownKind) {
      this.breakdownKind = nextKind;
      this.breakdownExpanded = false;
      this.store.triggerHapticPreset('selection');
    }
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
        Refresh({ refreshing: $$this.isRefreshing }) {
          List({ space: OrbitTokens.SPACE_MD }) {
            if (this.resolvedHostId().length === 0) {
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
              // Section 1: Live Subscription Quotas (top priority, deterministic multi-account order)
              if (this.hasQuotaSection) {
                ListItem() {
                  OrbitSectionHeader({
                    title: $r('app.string.settings_usage_live_quotas'),
                    isFirst: true
                  })
                }

                ListItemGroup() {
                  Repeat<MobileProviderQuotaVm>(this.partitionedQuotas.active)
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
                                                Text(wRi.item.countdownText)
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
                                      .key((win: MobileQuotaWindowVm): string => win.key)
                                  }
                                  .width('100%')
                                })
                                .key((grp: MobileQuotaWindowGroupVm): string => grp.key)
                            }
                            .width('100%')
                          }
                        }
                        .width('100%')
                        .padding(OrbitTokens.SPACE_LG)
                      }
                    })
                    .key((q: MobileProviderQuotaVm): string => q.key)

                  Repeat<MobileQuotaErrorVm>(this.partitionedQuotas.errors)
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
                    .key((e: MobileQuotaErrorVm): string => e.key)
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
              }

              // Section 2: Spend Overview + 7D/30D period selector
              ListItem() {
                OrbitSectionHeader({
                  title: $r('app.string.settings_usage_spend_section'),
                  isFirst: !this.hasQuotaSection
                })
              }

              ListItem() {
                Column() {
                  ForEach(
                    this.usagePeriodBindings,
                    (binding: OrbitSettingsControlBinding): void => {
                      CapsuleSegmentButtonV2({
                        items: this.periodItems,
                        selectedIndex: this.periodIndex,
                        onItemClicked: (idx: number): void => {
                          this.selectUsagePeriod(binding, idx);
                        },
                        itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                        itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                        itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                        itemMinHeight: LengthMetrics.vp(OrbitTokens.HIT_COMPACT)
                      })
                        .width('100%')
                    },
                    (binding: OrbitSettingsControlBinding): string => `usage_period_${binding.renderKey}`
                  )
                }
                .width('100%')
              }

              if (this.loading && this.spendOverviewVm === null) {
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

              if (this.errorText.length > 0) {
                ListItem() {
                  Text(this.errorText)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .width('100%')
                    .padding(OrbitTokens.SPACE_MD)
                    .backgroundColor(ORBIT_COLOR.listCard)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                }
              }

              if (this.spendOverviewVm !== null) {
                ListItemGroup() {
                  ListItem() {
                    if (!this.spendOverviewVm.hasActivity) {
                      Row() {
                        Text($r('app.string.settings_usage_no_activity'))
                          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      }
                      .width('100%')
                      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                      .padding(OrbitTokens.SPACE_LG)
                      .alignItems(VerticalAlign.Center)
                    } else {
                      Column({ space: OrbitTokens.SPACE_XS }) {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text(this.spendOverviewVm.totalCostText)
                            .fontSize(22)
                            .fontWeight(FontWeight.Medium)
                            .fontColor(ORBIT_COLOR.fgPrimary)
                            .fontFeature('"tnum" 1')
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .flexShrink(0)
                          if (this.spendOverviewVm.hasPositiveCost) {
                            Text(
                              $r(
                                'app.string.settings_usage_per_active_day',
                                this.spendOverviewVm.perActiveDayText
                              )
                            )
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .constraintSize({ minWidth: 0 })
                              .flexShrink(1)
                          }
                        }
                        .width('100%')
                        .justifyContent(FlexAlign.Start)
                        .alignItems(VerticalAlign.Bottom)
                        .clip(true)

                        Flex({
                          wrap: FlexWrap.Wrap,
                          alignItems: ItemAlign.Center,
                          space: {
                            main: LengthMetrics.vp(OrbitTokens.SPACE_XS),
                            cross: LengthMetrics.vp(OrbitTokens.SPACE_MICRO)
                          }
                        }) {
                          Text(
                            $r(
                              'app.string.settings_usage_tokens_turns_value',
                              this.spendOverviewVm.totalTokensCompact,
                              this.spendOverviewVm.totalTurns
                            )
                          )
                            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                            .fontFeature('"tnum" 1')
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          if (this.spendOverviewVm.hasCacheSavings) {
                            Text('·')
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                            Text(
                              $r(
                                'app.string.settings_usage_cache_saved_inline',
                                this.spendOverviewVm.cacheSavingsText
                              )
                            )
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDirect, FontWeight.Medium))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          }
                        }
                        .width('100%')
                      }
                      .width('100%')
                      .padding(OrbitTokens.SPACE_LG)
                      .accessibilityGroup(true)
                    }
                  }

                  if (this.hasAnyBreakdownData) {
                    ListItem() {
                      Column() {
                        ForEach(
                          this.breakdownBindings,
                          (binding: OrbitSettingsControlBinding): void => {
                            CapsuleSegmentButtonV2({
                              items: this.breakdownItems,
                              selectedIndex: this.breakdownIndex,
                              onItemClicked: (idx: number): void => {
                                this.selectBreakdownKind(binding, idx);
                              },
                              itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                              itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                              itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                              itemMinHeight: LengthMetrics.vp(34)
                            })
                              .width('100%')
                          },
                          (binding: OrbitSettingsControlBinding): string => `usage_bd_${binding.renderKey}`
                        )
                      }
                      .width('100%')
                      .padding({
                        left: OrbitTokens.SPACE_LG,
                        right: OrbitTokens.SPACE_LG,
                        top: OrbitTokens.SPACE_MD,
                        bottom: OrbitTokens.SPACE_MD
                      })
                    }

                    Repeat<MobileUsageBreakdownRowVm>(this.visibleBreakdownRows)
                      .each((ri: RepeatItem<MobileUsageBreakdownRowVm>): void => {
                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            if (ri.item.provider.length > 0) {
                              OrbitProviderBrandIcon({ provider: ri.item.provider, iconSize: 15 })
                            } else {
                              SymbolGlyph($r('sys.symbol.folder'))
                                .fontSize(15)
                                .fontColor([ORBIT_COLOR.fgMuted])
                                .flexShrink(0)
                            }
                            Column({ space: 3 }) {
                              Row({ space: OrbitTokens.SPACE_SM }) {
                                Text(ri.item.label)
                                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                  .maxLines(1)
                                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                                  .layoutWeight(1)
                                Progress({
                                  value: ri.item.barPercent,
                                  total: 100,
                                  type: ProgressType.Linear
                                })
                                  .width(48)
                                  .color(ORBIT_COLOR.fgSecondary)
                                  .backgroundColor(ORBIT_COLOR.subtleSurface)
                                  .style({ strokeWidth: 3.5, enableSmoothEffect: false })
                                  .flexShrink(0)
                                Text(ri.item.valueText)
                                  .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                  .fontFeature('"tnum" 1')
                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                  .maxLines(1)
                                  .flexShrink(0)
                              }
                              .width('100%')
                              .alignItems(VerticalAlign.Center)

                              Row({ space: OrbitTokens.SPACE_SM }) {
                                Text(
                                  $r(
                                    'app.string.settings_usage_tokens_turns_value',
                                    ri.item.compactTokens,
                                    ri.item.turns
                                  )
                                )
                                  .attributeModifier(orbitTextCaption(ORBIT_COLOR.fgMuted))
                                  .fontFeature('"tnum" 1')
                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                  .maxLines(1)
                                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                                  .layoutWeight(1)
                                Text(ri.item.shareText)
                                  .attributeModifier(orbitTextCaption(ORBIT_COLOR.fgMuted))
                                  .fontFeature('"tnum" 1')
                                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                  .maxLines(1)
                                  .flexShrink(0)
                              }
                              .width('100%')
                            }
                            .layoutWeight(1)
                          }
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                          .padding({
                            left: OrbitTokens.SPACE_LG,
                            right: OrbitTokens.SPACE_LG,
                            top: OrbitTokens.SPACE_SM,
                            bottom: OrbitTokens.SPACE_SM
                          })
                          .alignItems(VerticalAlign.Center)
                          .accessibilityGroup(true)
                        }
                      })
                      .key((row: MobileUsageBreakdownRowVm): string => row.key)

                    if (this.hiddenBreakdownCount > 0) {
                      ListItem() {
                        Row() {
                          Text(
                            this.breakdownExpanded
                              ? $r('app.string.settings_usage_show_less')
                              : $r('app.string.settings_usage_show_more', this.hiddenBreakdownCount)
                          )
                            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .justifyContent(FlexAlign.Center)
                        .alignItems(VerticalAlign.Center)
                        .onClick((): void => {
                          this.store.triggerHapticPreset('selection');
                          this.breakdownExpanded = !this.breakdownExpanded;
                        })
                      }
                    }
                  }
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
              }

              if (!this.hasQuotaSection && !this.loading) {
                ListItem() {
                  Text($r('app.string.settings_usage_no_quotas'))
                    .attributeModifier(orbitTextCaption(ORBIT_COLOR.fgMuted))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS, top: OrbitTokens.SPACE_XS })
                    .width('100%')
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
            bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
          })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
        .pullToRefresh(true)
        .onRefreshing((): void => {
          this.handlePullRefresh();
        })
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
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
        void this.loadUsage();
      }
    })
    .onHidden(() => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.loading = false;
    })
  }
}
