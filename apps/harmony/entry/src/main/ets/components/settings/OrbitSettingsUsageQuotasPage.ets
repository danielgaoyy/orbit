import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ProviderQuotaDto,
  QuotaDepletionForecastDto,
  QuotaWindowDto,
  UsageDailyPointDto,
  UsageInsightsSnapshotDto,
  UsageModelBreakdownDto,
  UsageProjectBreakdownDto,
  basenameOfPath,
  formatProviderLabel,
  formatQuotaResetCountdown
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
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
  settleSettingsPullRefreshWork
} from './OrbitSettingsNavModel';

interface UsageModelRowVm {
  key: string;
  model: string;
  subtitle: string;
  costText: string;
}

interface UsageProjectRowVm {
  key: string;
  name: string;
  compactTokens: string;
  turns: number;
  costText: string;
}

interface UsageForecastRowVm {
  key: string;
  title: string;
  burnRateText: string;
  remainingPercentRounded: number;
  likelyExhaust: boolean;
}

interface UsageDailyRowVm {
  key: string;
  date: string;
  summaryText: string;
}

interface UsageSnapshotVm {
  totalCostText: string;
  cacheSavingsText: string;
  totalTokensCompact: string;
  totalTurns: number;
  topModels: UsageModelRowVm[];
  topProjects: UsageProjectRowVm[];
  forecasts: UsageForecastRowVm[];
  recentDaily: UsageDailyRowVm[];
}

interface QuotaWindowVm {
  key: string;
  label: string;
  countdownText: string;
  remainingPercent: number;
  remainingPercentClamped: number;
  remainingPercentRounded: number;
}

interface ProviderQuotaVm {
  key: string;
  provider: string;
  providerLabel: string;
  accountLabel: string;
  creditsText: string;
  errorText: string;
  windows: QuotaWindowVm[];
}

function formatTokenCompactPure(n: number): string {
  if (n >= 1000000000) {
    return `${(n / 1000000000).toFixed(2)}B`;
  }
  if (n >= 1000000) {
    return `${(n / 1000000).toFixed(2)}M`;
  }
  if (n >= 1000) {
    return `${(n / 1000).toFixed(1)}k`;
  }
  return `${n}`;
}

function formatUsdPure(n: number): string {
  const neg = n < 0;
  const fixed = Math.abs(n).toFixed(2);
  const dotIdx = fixed.indexOf('.');
  const rawInt = dotIdx >= 0 ? fixed.substring(0, dotIdx) : fixed;
  const fracPart = dotIdx >= 0 ? fixed.substring(dotIdx + 1) : '00';
  let intPart = '';
  let count = 0;
  for (let i = rawInt.length - 1; i >= 0; i--) {
    if (count > 0 && count % 3 === 0) {
      intPart = `,${intPart}`;
    }
    intPart = `${rawInt.charAt(i)}${intPart}`;
    count += 1;
  }
  return `${neg ? '-' : ''}$${intPart}.${fracPart}`;
}

@ComponentV2
export struct OrbitSettingsUsageQuotasPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private selectedDays: number = 7;
  @Local private snapshot: UsageInsightsSnapshotDto | null = null;
  @Local private loading: boolean = false;
  @Local private isRefreshing: boolean = false;
  @Local private errorText: string = '';
  @Local private visibleEpoch: number = 1;
  @Local private periodItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.settings_usage_7d') },
    { text: $r('app.string.settings_usage_30d') }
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
  get quotas(): ProviderQuotaDto[] {
    const _rev = this.store.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return [];
    }
    const target = this.resolvedHostId();
    const detail = target.length > 0 ? this.store.hostDetailFor(target) : null;
    return detail !== null ? detail.quotas : [];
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

  private quotaSemanticColor(remainingPercent: number): ResourceColor {
    if (remainingPercent < 10) {
      return ORBIT_COLOR.statusDanger;
    }
    if (remainingPercent <= 30) {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.statusDirect;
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
  get usageSnapshotVm(): UsageSnapshotVm | null {
    const snap = this.snapshot;
    if (snap === null) {
      return null;
    }
    const totalTokens =
      snap.total_input_tokens +
      snap.total_output_tokens +
      snap.total_cache_read_tokens +
      (snap.total_cache_write_tokens ?? 0);

    const topModels: UsageModelRowVm[] = [];
    const modelCount = Math.min(6, snap.by_model.length);
    for (let i = 0; i < modelCount; i++) {
      const row: UsageModelBreakdownDto = snap.by_model[i];
      const rowTokens =
        row.input_tokens +
        row.output_tokens +
        row.cache_read_tokens +
        (row.cache_write_tokens ?? 0);
      topModels.push({
        key: `um_${row.provider}_${row.model}`,
        model: row.model,
        subtitle: `${formatProviderLabel(row.provider)} · ${formatTokenCompactPure(rowTokens)}`,
        costText: formatUsdPure(row.cost_usd)
      });
    }

    const topProjects: UsageProjectRowVm[] = [];
    const projCount = Math.min(5, snap.by_project.length);
    for (let i = 0; i < projCount; i++) {
      const proj: UsageProjectBreakdownDto = snap.by_project[i];
      const base = basenameOfPath(proj.workspace_cwd);
      topProjects.push({
        key: `up_${proj.workspace_cwd}`,
        name: base.length > 0 ? base : proj.workspace_cwd,
        compactTokens: formatTokenCompactPure(proj.total_tokens),
        turns: proj.turns,
        costText: formatUsdPure(proj.cost_usd)
      });
    }

    const forecasts: UsageForecastRowVm[] = [];
    for (let i = 0; i < snap.forecasts.length; i++) {
      const fc: QuotaDepletionForecastDto = snap.forecasts[i];
      forecasts.push({
        key: `fc_${fc.provider}_${fc.window_label}`,
        title: `${formatProviderLabel(fc.provider)} · ${fc.window_label}`,
        burnRateText: `${fc.burn_rate_pct_per_hour.toFixed(1)}%/h`,
        remainingPercentRounded: Math.round(Math.min(100, Math.max(0, fc.remaining_percent))),
        likelyExhaust: fc.likely_to_exhaust_before_reset
      });
    }

    const recentDaily: UsageDailyRowVm[] = [];
    const dailyStart = Math.max(0, snap.daily.length - 7);
    for (let i = dailyStart; i < snap.daily.length; i++) {
      const pt: UsageDailyPointDto = snap.daily[i];
      const ptTokens =
        pt.input_tokens +
        pt.output_tokens +
        pt.cache_read_tokens +
        (pt.cache_write_tokens ?? 0);
      recentDaily.push({
        key: `ud_${pt.date}`,
        date: pt.date,
        summaryText: `${formatTokenCompactPure(ptTokens)} · ${formatUsdPure(pt.cost_usd)}`
      });
    }

    return {
      totalCostText: formatUsdPure(snap.total_cost_usd),
      cacheSavingsText: formatUsdPure(snap.total_cache_savings_usd),
      totalTokensCompact: formatTokenCompactPure(totalTokens),
      totalTurns: snap.total_turns,
      topModels: topModels,
      topProjects: topProjects,
      forecasts: forecasts,
      recentDaily: recentDaily
    };
  }

  @Computed
  get quotaVms(): ProviderQuotaVm[] {
    const rawQuotas = this.quotas;
    const out: ProviderQuotaVm[] = [];
    for (let i = 0; i < rawQuotas.length; i++) {
      const q = rawQuotas[i];
      const wins: QuotaWindowVm[] = [];
      for (let j = 0; j < q.windows.length; j++) {
        const win: QuotaWindowDto = q.windows[j];
        const remaining = Math.min(100, Math.max(0, 100 - win.used_percent));
        const clamped = Math.round(remaining);
        const displayLabel = win.label
          .replace(' Limit Remaining', '')
          .replace(' Remaining', '');
        wins.push({
          key: `qw_${q.provider}_${win.label}`,
          label: displayLabel,
          countdownText: formatQuotaResetCountdown(win.resets_at),
          remainingPercent: remaining,
          remainingPercentClamped: clamped,
          remainingPercentRounded: clamped
        });
      }
      out.push({
        key: `pq_${q.provider}`,
        provider: q.provider,
        providerLabel: formatProviderLabel(q.provider),
        accountLabel: q.account_label ?? '',
        creditsText: q.credits_remaining !== null ? `$${q.credits_remaining.toFixed(2)}` : '',
        errorText: q.error ?? '',
        windows: wins
      });
    }
    return out;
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
        this.errorText = '';
        this.store.triggerHapticPreset('selection');
        void this.loadUsage();
      }
    }
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.isRefreshing }) {
          List({ space: OrbitTokens.SPACE_MD }) {
            // Period switcher (full width; refresh via pull-to-refresh)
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
              if (this.loading && this.usageSnapshotVm === null) {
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

              if (this.usageSnapshotVm !== null) {
                ListItem() {
                  OrbitSectionHeader({ title: $r('app.string.settings_usage_summary_section'), isFirst: true })
                }

                ListItemGroup() {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text($r('app.string.settings_usage_total_cost'))
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .flexShrink(0)
                      Text(this.usageSnapshotVm.totalCostText)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .fontFeature('"tnum" 1')
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .textAlign(TextAlign.End)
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

                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text($r('app.string.settings_usage_cache_savings'))
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .flexShrink(0)
                      Text(this.usageSnapshotVm.cacheSavingsText)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.statusDirect))
                        .fontFeature('"tnum" 1')
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .textAlign(TextAlign.End)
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

                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text($r('app.string.settings_usage_tokens_turns'))
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .flexShrink(0)
                      Text(
                        $r(
                          'app.string.settings_usage_tokens_turns_value',
                          this.usageSnapshotVm.totalTokensCompact,
                          this.usageSnapshotVm.totalTurns
                        )
                      )
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                        .fontFeature('"tnum" 1')
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .textAlign(TextAlign.End)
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

                if (this.usageSnapshotVm.topModels.length > 0) {
                  ListItem() {
                    OrbitSectionHeader({ title: $r('app.string.settings_usage_by_model') })
                  }
                  ListItemGroup() {
                    Repeat<UsageModelRowVm>(this.usageSnapshotVm.topModels)
                      .each((ri: RepeatItem<UsageModelRowVm>): void => {
                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Column({ space: 2 }) {
                              Text(ri.item.model)
                                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                              Text(ri.item.subtitle)
                                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                                .fontFeature('"tnum" 1')
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                            }
                            .alignItems(HorizontalAlign.Start)
                            .layoutWeight(1)

                            Text(ri.item.costText)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .flexShrink(0)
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
                      .key((row: UsageModelRowVm): string => row.key)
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

                if (this.usageSnapshotVm.topProjects.length > 0) {
                  ListItem() {
                    OrbitSectionHeader({ title: $r('app.string.settings_usage_by_project') })
                  }
                  ListItemGroup() {
                    Repeat<UsageProjectRowVm>(this.usageSnapshotVm.topProjects)
                      .each((ri: RepeatItem<UsageProjectRowVm>): void => {
                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Column({ space: 2 }) {
                              Text(ri.item.name)
                                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                              Text(
                                $r(
                                  'app.string.settings_usage_tokens_turns_value',
                                  ri.item.compactTokens,
                                  ri.item.turns
                                )
                              )
                                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                                .fontFeature('"tnum" 1')
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                            }
                            .alignItems(HorizontalAlign.Start)
                            .layoutWeight(1)

                            Text(ri.item.costText)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .flexShrink(0)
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
                      .key((proj: UsageProjectRowVm): string => proj.key)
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

                if (this.usageSnapshotVm.forecasts.length > 0) {
                  ListItem() {
                    OrbitSectionHeader({ title: $r('app.string.settings_usage_forecasts') })
                  }
                  ListItemGroup() {
                    Repeat<UsageForecastRowVm>(this.usageSnapshotVm.forecasts)
                      .each((ri: RepeatItem<UsageForecastRowVm>): void => {
                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Column({ space: 2 }) {
                              Text(ri.item.title)
                                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                              Text(ri.item.burnRateText)
                                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                                .fontFeature('"tnum" 1')
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                            }
                            .alignItems(HorizontalAlign.Start)
                            .layoutWeight(1)

                            Text($r('app.string.settings_usage_left_pct', ri.item.remainingPercentRounded))
                              .attributeModifier(
                                orbitTextMono(
                                  ri.item.likelyExhaust
                                    ? ORBIT_COLOR.statusWarning
                                    : ORBIT_COLOR.statusDirect
                                )
                              )
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .flexShrink(0)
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
                      .key((fc: UsageForecastRowVm): string => fc.key)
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

                if (this.usageSnapshotVm.recentDaily.length > 0) {
                  ListItem() {
                    OrbitSectionHeader({ title: $r('app.string.settings_usage_daily') })
                  }
                  ListItemGroup() {
                    Repeat<UsageDailyRowVm>(this.usageSnapshotVm.recentDaily)
                      .each((ri: RepeatItem<UsageDailyRowVm>): void => {
                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Text(ri.item.date)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .flexShrink(0)
                            Text(ri.item.summaryText)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .textAlign(TextAlign.End)
                              .layoutWeight(1)
                          }
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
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
                      .key((pt: UsageDailyRowVm): string => pt.key)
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
              }

              // Live Provider Quotas
              ListItem() {
                OrbitSectionHeader({ title: $r('app.string.settings_usage_live_quotas') })
              }

              ListItemGroup() {
                if (this.quotaVms.length === 0) {
                  ListItem() {
                    Row() {
                      Text($r('app.string.settings_usage_no_quotas'))
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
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
                  }
                } else {
                  Repeat<ProviderQuotaVm>(this.quotaVms)
                    .each((qRi: RepeatItem<ProviderQuotaVm>): void => {
                      ListItem() {
                        Column({ space: OrbitTokens.SPACE_SM }) {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            OrbitProviderBrandIcon({ provider: qRi.item.provider, iconSize: 16 })
                            Text(qRi.item.providerLabel)
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .flexShrink(0)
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
                                .attributeModifier(orbitTextMono(ORBIT_COLOR.statusDirect, FontWeight.Medium))
                                .fontFeature('"tnum" 1')
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .flexShrink(0)
                            }
                          }
                          .width('100%')
                          .alignItems(VerticalAlign.Center)
                          .accessibilityGroup(true)

                          if (qRi.item.errorText.length > 0) {
                            Text(qRi.item.errorText)
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .width('100%')
                          }

                          if (qRi.item.windows.length > 0) {
                            Repeat<QuotaWindowVm>(qRi.item.windows)
                              .each((wRi: RepeatItem<QuotaWindowVm>): void => {
                                Column({ space: OrbitTokens.SPACE_XS }) {
                                  Row({ space: OrbitTokens.SPACE_SM }) {
                                    Text(wRi.item.label)
                                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                      .layoutWeight(1)
                                      .maxLines(1)
                                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                                    if (wRi.item.countdownText.length > 0) {
                                      Text(wRi.item.countdownText)
                                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                                        .fontFeature('"tnum" 1')
                                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                        .maxLines(1)
                                        .flexShrink(0)
                                    }
                                    Text($r('app.string.settings_usage_left_pct', wRi.item.remainingPercentRounded))
                                      .attributeModifier(
                                        orbitTextMono(this.quotaSemanticColor(wRi.item.remainingPercent), FontWeight.Medium)
                                      )
                                      .fontFeature('"tnum" 1')
                                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                      .maxLines(1)
                                      .flexShrink(0)
                                  }
                                  .width('100%')
                                  .alignItems(VerticalAlign.Center)

                                  Progress({
                                    value: wRi.item.remainingPercentClamped,
                                    total: 100,
                                    type: ProgressType.Linear
                                  })
                                    .width('100%')
                                    .color(this.quotaSemanticColor(wRi.item.remainingPercent))
                                    .backgroundColor(ORBIT_COLOR.subtleSurface)
                                    .style({ strokeWidth: 4, enableSmoothEffect: !this.store.shellStore.reducedMotion })
                                }
                                .width('100%')
                                .accessibilityGroup(true)
                              })
                              .key((win: QuotaWindowVm): string => win.key)
                          }
                        }
                        .width('100%')
                        .padding(OrbitTokens.SPACE_LG)
                      }
                    })
                    .key((q: ProviderQuotaVm): string => q.key)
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
          }
          .width('100%')
          .height('100%')
          .padding({
            left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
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
