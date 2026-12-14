import { OrbitHapticPreset } from '../../model/OrbitDeviceBridge';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  CliHarnessStatusDto,
  HostCardDto,
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  ThinkingOptionSpecDto,
  formatProviderLabel
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  ORBIT_INLINE_PILL_HIT_REGIONS,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitInteractiveRowBg,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitOptionsPopover,
  OrbitSectionHeader,
  OrbitSelectOption,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { formatCompactSidebarHostLabel } from '../shell/TopBarDisplayModel';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import {
  OrbitEffortSlider,
  orbitEffortFullLabelResource,
  orbitEffortTierVisualSpec
} from '../composer/OrbitEffortSlider';
import {
  OrbitSettingsControlBinding,
  OrbitSettingsRequestGuard,
  createSettingsControlBinding,
  isSettingsControlBindingActive,
  resolveSettingsDetailSafeLeftVp
} from './OrbitSettingsNavModel';

export { OrbitSettingsUsageQuotasPage } from './OrbitSettingsUsageQuotasPage';

interface AgentsModelOptionBinding {
  spec: ProviderModelSpecDto;
  control: OrbitSettingsControlBinding;
}

interface AgentsProviderCatalogBinding {
  catalog: ProviderModelCatalogDto;
  harness: CliHarnessStatusDto | null;
  control: OrbitSettingsControlBinding;
}

interface AgentsHostOptionVm {
  hostId: string;
  label: string;
}

const DEFAULT_FALLBACK_EFFORT_SPECS: ThinkingOptionSpecDto[] = [
  { effort: 'low', label: 'Low', is_default: false },
  { effort: 'medium', label: 'Medium', is_default: true },
  { effort: 'high', label: 'High', is_default: false },
  { effort: 'xhigh', label: 'Extra High', is_default: false }
];

@ComponentV2
export struct OrbitSettingsAgentsModelsPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  @Local private cliHarnesses: CliHarnessStatusDto[] = [];
  @Local private updatingHarnessId: string = '';
  @Local private showAllProviders: boolean = false;
  @Local private overrideHostId: string = '';
  @Local private showHostMenu: boolean = false;
  @Local private showProviderMenu: boolean = false;
  @Local private showModelMenu: boolean = false;
  @Local private visibleEpoch: number = 1;
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    if (this.overrideHostId.trim().length > 0) {
      return this.overrideHostId.trim();
    }
    if (this.hostId.trim().length > 0) {
      return this.hostId.trim();
    }
    if (this.store.selectedHostId.trim().length > 0) {
      return this.store.selectedHostId.trim();
    }
    return this.store.hosts.length > 0 ? this.store.hosts[0].host_id : '';
  }

  @Computed
  get hostOptions(): AgentsHostOptionVm[] {
    const hosts: HostCardDto[] = this.store.hosts;
    const names: string[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      names.push(hosts[i].display_name);
    }
    const out: AgentsHostOptionVm[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      const h = hosts[i];
      const compact = formatCompactSidebarHostLabel(h.display_name, names);
      out.push({
        hostId: h.host_id,
        label: compact.length > 0 ? compact : h.display_name
      });
    }
    return out;
  }

  @Computed
  get resolvedHostLabel(): string {
    const target = this.resolvedHostId();
    const opts = this.hostOptions;
    for (let i = 0; i < opts.length; i += 1) {
      if (opts[i].hostId === target) {
        return opts[i].label;
      }
    }
    return opts.length > 0 ? opts[0].label : '';
  }

  private currentAgentsActionBinding(scopeKey: string): OrbitSettingsControlBinding {
    return createSettingsControlBinding(
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      this.visibleEpoch,
      scopeKey
    );
  }

  private isAgentsActionActive(binding: OrbitSettingsControlBinding): boolean {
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

  @Computed
  get targetDefaultProvider(): string {
    const _rev = this.store.hostDefaultPrefsRevision + this.store.fleetStore.hostDetailRevision;
    return _rev >= 0 ? this.store.getHostDefaultProvider(this.resolvedHostId()) : this.store.composerProvider;
  }

  @Computed
  get targetDefaultModel(): string {
    const _rev = this.store.hostDefaultPrefsRevision + this.store.fleetStore.hostDetailRevision;
    return _rev >= 0 ? this.store.getHostDefaultModel(this.resolvedHostId()) : this.store.composerModel;
  }

  @Computed
  get targetDefaultEffort(): string {
    const _rev = this.store.hostDefaultPrefsRevision + this.store.fleetStore.hostDetailRevision;
    return _rev >= 0 ? this.store.getHostDefaultEffort(this.resolvedHostId()) : this.store.composerEffort;
  }

  @Computed
  get hostInstalledProviderIds(): string[] {
    const _rev = this.store.fleetStore.hostDetailRevision + this.store.fleetStore.fleetRevision;
    if (_rev < 0) {
      return [];
    }
    const target = this.resolvedHostId();
    if (target.length === 0) {
      return [];
    }
    const detail = this.store.hostDetailFor(target);
    let rawList: string[] = [];
    if (detail !== null && detail.host.available_providers.length > 0) {
      rawList = detail.host.available_providers;
    } else {
      for (let i = 0; i < this.store.hosts.length; i++) {
        if (this.store.hosts[i].host_id === target && this.store.hosts[i].available_providers.length > 0) {
          rawList = this.store.hosts[i].available_providers;
          break;
        }
      }
    }
    const deduped: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (let i = 0; i < rawList.length; i++) {
      const clean = rawList[i].trim();
      const key = clean.toLowerCase();
      if (clean.length === 0 || seen.has(key)) {
        continue;
      }
      seen.add(key);
      deduped.push(clean);
    }
    return deduped;
  }

  @Computed
  get allProviderCatalogs(): ProviderModelCatalogDto[] {
    const _rev = this.store.fleetStore.hostDetailRevision + this.store.fleetStore.fleetRevision;
    if (_rev < 0) {
      return [];
    }
    const target = this.resolvedHostId();
    const detail = target.length > 0 ? this.store.hostDetailFor(target) : null;
    const rawCatalogs: ProviderModelCatalogDto[] =
      detail !== null && detail.provider_catalogs.length > 0
        ? detail.provider_catalogs
        : this.store.providerCatalogsForHost(target);
    const deduped: ProviderModelCatalogDto[] = [];
    const seen: Set<string> = new Set<string>();
    for (let i = 0; i < rawCatalogs.length; i++) {
      const cat = rawCatalogs[i];
      const key = cat.provider.trim().toLowerCase();
      if (key.length === 0 || seen.has(key)) {
        continue;
      }
      seen.add(key);
      deduped.push(cat);
    }
    return deduped;
  }

  @Computed
  get installedProviderCatalogs(): ProviderModelCatalogDto[] {
    const all = this.allProviderCatalogs;
    const installedIds = this.hostInstalledProviderIds;
    if (installedIds.length === 0) {
      return all;
    }
    const byKey: Map<string, ProviderModelCatalogDto> = new Map<string, ProviderModelCatalogDto>();
    for (let i = 0; i < all.length; i++) {
      byKey.set(all[i].provider.trim().toLowerCase(), all[i]);
    }
    const out: ProviderModelCatalogDto[] = [];
    for (let i = 0; i < installedIds.length; i++) {
      const prov = installedIds[i];
      const matched = byKey.get(prov.toLowerCase());
      if (matched !== undefined) {
        out.push(matched);
      } else {
        out.push({
          provider: prov,
          models: [],
          configured_default_model: null,
          configured_default_effort: null
        });
      }
    }
    return out;
  }

  @Computed
  get configuredProviderCatalogs(): ProviderModelCatalogDto[] {
    const installed = this.installedProviderCatalogs;
    const defaultProv = this.targetDefaultProvider.trim().toLowerCase();
    const installedHarnessProviders: Set<string> = new Set<string>();
    for (let i = 0; i < this.cliHarnesses.length; i += 1) {
      const h = this.cliHarnesses[i];
      const prov = (h.provider ?? '').trim().toLowerCase();
      if (h.installed && prov.length > 0) {
        installedHarnessProviders.add(prov);
      }
    }
    const configured: ProviderModelCatalogDto[] = [];
    for (let i = 0; i < installed.length; i += 1) {
      const cat = installed[i];
      const key = cat.provider.trim().toLowerCase();
      if (cat.models.length > 0 || key === defaultProv || installedHarnessProviders.has(key)) {
        configured.push(cat);
      }
    }
    return configured.length > 0 ? configured : installed;
  }

  @Computed
  get displayedProviderCatalogs(): ProviderModelCatalogDto[] {
    if (this.showAllProviders) {
      return this.allProviderCatalogs;
    }
    return this.configuredProviderCatalogs;
  }

  @Computed
  get selectableDefaultProviders(): ProviderModelCatalogDto[] {
    const configured = this.configuredProviderCatalogs;
    if (configured.length > 0) {
      return configured;
    }
    return this.allProviderCatalogs;
  }

  @Computed
  get hasHiddenUninstalledProviders(): boolean {
    return this.allProviderCatalogs.length > this.configuredProviderCatalogs.length;
  }

  @Computed
  get targetDefaultModelLabel(): string {
    const raw = this.targetDefaultModel.trim();
    if (raw.length === 0) {
      return '';
    }
    const models = this.activeProviderModels;
    for (let i = 0; i < models.length; i++) {
      if (models[i].id === raw && models[i].label.trim().length > 0) {
        return models[i].label.trim();
      }
    }
    return raw;
  }

  @Computed get toggleAllProvidersBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('prov_toggle_all')];
  }

  @Computed
  get harnessActionBusy(): boolean {
    return this.updatingHarnessId.length > 0;
  }

  @Computed
  get activeProviderModels(): ProviderModelSpecDto[] {
    const _rev = this.store.fleetStore.hostDetailRevision + this.store.hostDefaultPrefsRevision;
    if (_rev < 0) {
      return [];
    }
    return this.store.modelsForHostProvider(this.resolvedHostId(), this.targetDefaultProvider);
  }

  @Computed
  get boundSelectableProviders(): AgentsProviderCatalogBinding[] {
    const control = this.currentAgentsActionBinding('agent_default_provider');
    const cats = this.selectableDefaultProviders;
    const out: AgentsProviderCatalogBinding[] = [];
    for (let i = 0; i < cats.length; i++) {
      out.push({ catalog: cats[i], harness: null, control: control });
    }
    return out;
  }

  @Computed
  get boundProviderModels(): AgentsModelOptionBinding[] {
    const control = this.currentAgentsActionBinding('agent_model');
    const models = this.activeProviderModels;
    const out: AgentsModelOptionBinding[] = [];
    for (let i = 0; i < models.length; i++) {
      out.push({ spec: models[i], control: control });
    }
    return out;
  }

  @Computed
  get boundProviderCatalogs(): AgentsProviderCatalogBinding[] {
    const control = this.currentAgentsActionBinding('agent_provider');
    const cats = this.displayedProviderCatalogs;
    const harnessByProvider: Map<string, CliHarnessStatusDto> = new Map<string, CliHarnessStatusDto>();
    for (let i = 0; i < this.cliHarnesses.length; i++) {
      const h = this.cliHarnesses[i];
      const prov = (h.provider ?? '').trim().toLowerCase();
      if (prov.length > 0) {
        harnessByProvider.set(prov, h);
      }
    }
    const out: AgentsProviderCatalogBinding[] = [];
    for (let i = 0; i < cats.length; i++) {
      const key = cats[i].provider.trim().toLowerCase();
      out.push({
        catalog: cats[i],
        harness: harnessByProvider.get(key) ?? null,
        control: control
      });
    }
    return out;
  }

  @Computed
  get availableEffortSpecs(): ThinkingOptionSpecDto[] {
    const models = this.activeProviderModels;
    const selectedId = this.targetDefaultModel.trim();
    let matched: ProviderModelSpecDto | null = null;
    for (let i = 0; i < models.length; i++) {
      if (models[i].id === selectedId) {
        matched = models[i];
        break;
      }
    }
    if (matched === null && models.length > 0) {
      matched = models[0];
    }
    if (matched !== null && matched.thinking_options.length > 0) {
      const seen: string[] = [];
      const specs: ThinkingOptionSpecDto[] = [];
      for (let i = 0; i < matched.thinking_options.length; i++) {
        const opt = matched.thinking_options[i];
        const eff = opt.effort.trim();
        if (eff.length > 0 && !seen.includes(eff)) {
          seen.push(eff);
          specs.push(opt);
        }
      }
      if (specs.length > 0) {
        return specs;
      }
    }
    return DEFAULT_FALLBACK_EFFORT_SPECS;
  }

  @Computed
  get resolvedEffortSlug(): string {
    const explicit = this.targetDefaultEffort.trim();
    if (explicit.length > 0) {
      return explicit;
    }
    const specs = this.availableEffortSpecs;
    for (let i = 0; i < specs.length; i++) {
      if (specs[i].is_default) {
        return specs[i].effort;
      }
    }
    return specs.length > 0 ? specs[0].effort : '';
  }

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `agents_models:${this.resolvedHostId()}`,
        focusCooldownMs: 15_000,
        pollIntervalMs: 45_000,
        maxPollTicks: 6,
        shouldSkip: (): boolean =>
          this.resolvedHostId().length === 0 ||
          this.updatingHarnessId.length > 0,
        onRevalidate: async (): Promise<void> => {
          await this.autoRefreshPageData(false);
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
    this.guard.setVisible(true);
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.showHostMenu = false;
    this.showProviderMenu = false;
    this.showModelMenu = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
    this.updatingHarnessId = '';
  }

  @Monitor('hostId', 'overrideHostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.showHostMenu = false;
    this.showProviderMenu = false;
    this.showModelMenu = false;
    this.guard.invalidate(this.resolvedHostId(), 'cli_harnesses');
    this.cliHarnesses = [];
    this.updatingHarnessId = '';
    this.showAllProviders = false;
    if (this.pageMounted && this.pageVisible) {
      void this.autoRefreshPageData(false);
    }
  }

  private async refreshCliHarnessesAsync(target: string): Promise<void> {
    if (!this.pageMounted || !this.pageVisible || target.length === 0) {
      return;
    }
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guard.beginLoad(
      target,
      'cli_harnesses',
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
    const res = await this.store.listCliHarnessesScoped(target, true);
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    if (res.ok && res.data !== null) {
      this.cliHarnesses = res.data;
    }
  }

  private async autoRefreshPageData(forceRefresh: boolean): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      return;
    }
    const target = this.resolvedHostId();
    if (target.length === 0) {
      return;
    }
    this.store.refreshModelsForHostSilent(target, forceRefresh);
    const hostReload: Promise<void> = this.store.fleetStore
      .reloadHostAsync(target)
      .then((): void => {})
      .catch((_err: Object): void => {});
    await Promise.all<void>([
      hostReload,
      this.refreshCliHarnessesAsync(target)
    ]);
  }

  private updateSingleHarnessAction(
    harnessId: string,
    includeAcp: boolean,
    binding: OrbitSettingsControlBinding
  ): void {
    if (!this.isAgentsActionActive(binding) || binding.hostId.length === 0 || this.harnessActionBusy) {
      return;
    }
    const token = this.guard.beginItemWrite(
      binding.hostId,
      'cli_harnesses',
      `update:${harnessId}`,
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.updatingHarnessId = harnessId;
    this.store.triggerHapticPreset('action');
    this.store.updateCliHarnessesScoped(binding.hostId, [harnessId], includeAcp, true).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.updatingHarnessId = '';
      if (res.ok && res.data !== null) {
        const report = res.data;
        const first = report.results.length > 0 ? report.results[0] : null;
        if (report.failed_count > 0) {
          const detail = ((first?.error ?? first?.summary) ?? '').trim();
          this.store.showToastResource(
            $r('app.string.settings_agents_cli_update_failed_detail', detail),
            true,
            detail
          );
          this.store.triggerHapticPreset('warning');
        } else {
          this.store.showToastResource(
            $r(
              'app.string.settings_agents_cli_update_ok_summary',
              report.upgraded_count,
              report.up_to_date_count
            ),
            false
          );
          this.store.triggerHapticPreset('success');
        }
        void this.autoRefreshPageData(false);
      } else {
        const detail = res.errorDetail.trim();
        this.store.showToastResource($r('app.string.settings_agents_cli_update_failed_detail', detail), true, detail);
        this.store.triggerHapticPreset('warning');
      }
    }).catch((err: Object): void => {
      if (this.pageMounted && binding.visibleEpoch === this.visibleEpoch) {
        this.updatingHarnessId = '';
        const detail = err instanceof Error ? err.message.trim() : String(err).trim();
        this.store.showToastResource($r('app.string.settings_agents_cli_update_failed_detail', detail), true, detail);
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private selectDefaultProvider(hostId: string, provider: string): void {
    this.store.setHostDefaultProvider(hostId, provider);
    this.store.triggerHapticPreset('selection');
  }

  private selectDefaultModel(hostId: string, modelId: string): void {
    this.store.setHostDefaultModel(hostId, modelId);
    this.store.triggerHapticPreset('selection');
  }

  private selectDefaultEffort(hostId: string, effort: string): void {
    this.store.setHostDefaultEffort(hostId, effort);
  }

  @Computed
  get hostSelectOptions(): OrbitSelectOption[] {
    const active = this.resolvedHostId();
    const opts = this.hostOptions;
    const out: OrbitSelectOption[] = [];
    for (let i = 0; i < opts.length; i += 1) {
      out.push({
        id: opts[i].hostId,
        label: opts[i].label,
        selected: active === opts[i].hostId
      });
    }
    return out;
  }

  @Computed
  get providerSelectOptions(): OrbitSelectOption[] {
    const rows = this.boundSelectableProviders;
    const out: OrbitSelectOption[] = [];
    if (rows.length === 0) {
      out.push({
        id: this.targetDefaultProvider,
        label: formatProviderLabel(this.targetDefaultProvider),
        selected: true,
        provider: this.targetDefaultProvider
      });
      return out;
    }
    for (let i = 0; i < rows.length; i += 1) {
      const prov = rows[i].catalog.provider;
      out.push({
        id: prov,
        label: formatProviderLabel(prov),
        selected: this.targetDefaultProvider === prov,
        provider: prov
      });
    }
    return out;
  }

  @Computed
  get modelSelectOptions(): OrbitSelectOption[] {
    const rows = this.boundProviderModels;
    const out: OrbitSelectOption[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const spec = rows[i].spec;
      out.push({
        id: spec.id,
        label: spec.label || spec.id,
        selected: this.targetDefaultModel === spec.id
      });
    }
    return out;
  }

  @Builder
  private renderHostPickerPopover() {
    OrbitOptionsPopover({
      options: this.hostSelectOptions,
      menuWidth: OrbitTokens.MENU_WIDTH_COMPACT,
      onSelect: (hostId: string): void => {
        this.showHostMenu = false;
        this.overrideHostId = hostId;
        this.store.triggerHapticPreset('selection');
      }
    })
  }

  @Builder
  private renderProviderPickerPopover() {
    OrbitOptionsPopover({
      options: this.providerSelectOptions,
      menuWidth: OrbitTokens.MENU_WIDTH_SIDEBAR,
      onSelect: (provider: string): void => {
        this.showProviderMenu = false;
        const rows = this.boundSelectableProviders;
        for (let i = 0; i < rows.length; i += 1) {
          if (rows[i].catalog.provider === provider) {
            if (!this.isAgentsActionActive(rows[i].control)) {
              return;
            }
            this.selectDefaultProvider(rows[i].control.hostId, provider);
            return;
          }
        }
      }
    })
  }

  @Builder
  private renderModelPickerPopover() {
    OrbitOptionsPopover({
      options: this.modelSelectOptions,
      menuWidth: OrbitTokens.MENU_WIDTH_STANDARD,
      emptyLabel: $r('app.string.settings_agents_no_models'),
      onSelect: (modelId: string): void => {
        this.showModelMenu = false;
        const rows = this.boundProviderModels;
        for (let i = 0; i < rows.length; i += 1) {
          if (rows[i].spec.id === modelId) {
            if (!this.isAgentsActionActive(rows[i].control)) {
              return;
            }
            this.selectDefaultModel(rows[i].control.hostId, modelId);
            return;
          }
        }
      }
    })
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        List({ space: 0 }) {
            if (this.hostOptions.length > 1) {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text($r('app.string.settings_target_host_label'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .flexShrink(0)

                  Blank()

                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Text(this.resolvedHostLabel)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .constraintSize({ maxWidth: 160 })

                    SymbolGlyph($r('sys.symbol.chevron_down'))
                      .fontSize(11)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([ORBIT_COLOR.fgMuted])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .flexShrink(0)
                  }
                  .alignItems(VerticalAlign.Center)
                  .flexShrink(1)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .margin({ top: OrbitTokens.SPACE_SM })
                .borderRadius(OrbitTokens.RADIUS_LG)
                .attributeModifier(
                  orbitInteractiveRowBg(ORBIT_COLOR.listCard, ORBIT_COLOR.headerBtnPressed, true)
                )
                .alignItems(VerticalAlign.Center)
                .onClick((): void => {
                  this.showProviderMenu = false;
                  this.showModelMenu = false;
                  this.showHostMenu = !this.showHostMenu;
                })
                .bindPopup(this.showHostMenu, {
                  builder: this.renderHostPickerPopover(),
                  placement: Placement.BottomRight,
                  enableArrow: false,
                  targetSpace: OrbitTokens.SPACE_SM,
                  radius: OrbitTokens.HEADER_MENU_RADIUS,
                  shadow: ShadowStyle.OUTER_DEFAULT_MD,
                  backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
                  mask: true,
                  autoCancel: true,
                  focusable: true,
                  onStateChange: (event): void => {
                    if (!event.isVisible) {
                      this.showHostMenu = false;
                    }
                  }
                })
              }
            }

            // Default Composer Provider / Model / Effort (all 3 rows consistently interactive)
            ListItem() {
              OrbitSectionHeader({
                title: $r('app.string.settings_agents_defaults_section'),
                isFirst: this.hostOptions.length <= 1
              })
            }

            ListItemGroup() {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text($r('app.string.settings_agents_provider_label'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .flexShrink(0)
                  Blank()
                  OrbitProviderBrandIcon({ provider: this.targetDefaultProvider, iconSize: 15 })
                  Text(formatProviderLabel(this.targetDefaultProvider))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .flexShrink(1)
                    .constraintSize({ maxWidth: '50%' })
                  SymbolGlyph($r('sys.symbol.chevron_down'))
                    .fontSize(11)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([ORBIT_COLOR.fgMuted])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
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
                .focusable(true)
                .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                .hoverEffect(HoverEffect.Highlight)
                .accessibilityGroup(true)
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .accessibilityDescription($r('app.string.settings_agents_select_provider_hint'))
                .onClick((): void => {
                  this.showHostMenu = false;
                  this.showModelMenu = false;
                  this.showProviderMenu = !this.showProviderMenu;
                })
                .bindPopup(this.showProviderMenu, {
                  builder: this.renderProviderPickerPopover(),
                  placement: Placement.BottomRight,
                  enableArrow: false,
                  targetSpace: OrbitTokens.SPACE_SM,
                  radius: OrbitTokens.HEADER_MENU_RADIUS,
                  shadow: ShadowStyle.OUTER_DEFAULT_MD,
                  backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
                  mask: true,
                  autoCancel: true,
                  focusable: true,
                  onStateChange: (event): void => {
                    if (!event.isVisible) {
                      this.showProviderMenu = false;
                    }
                  }
                })
              }

              ListItem() {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text($r('app.string.settings_agents_model_label'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .flexShrink(0)
                  Blank()
                  Text(
                    this.targetDefaultModel.length > 0
                      ? this.targetDefaultModelLabel
                      : $r('app.string.common_default')
                  )
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .flexShrink(1)
                    .constraintSize({ maxWidth: '58%' })
                  SymbolGlyph($r('sys.symbol.chevron_down'))
                    .fontSize(11)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([ORBIT_COLOR.fgMuted])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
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
                .focusable(true)
                .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                .hoverEffect(HoverEffect.Highlight)
                .accessibilityGroup(true)
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .accessibilityDescription($r('app.string.settings_agents_select_model_hint'))
                .onClick((): void => {
                  this.showHostMenu = false;
                  this.showProviderMenu = false;
                  this.showModelMenu = !this.showModelMenu;
                })
                .bindPopup(this.showModelMenu, {
                  builder: this.renderModelPickerPopover(),
                  placement: Placement.BottomRight,
                  enableArrow: false,
                  targetSpace: OrbitTokens.SPACE_SM,
                  radius: OrbitTokens.HEADER_MENU_RADIUS,
                  shadow: ShadowStyle.OUTER_DEFAULT_MD,
                  backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
                  mask: true,
                  autoCancel: true,
                  focusable: true,
                  onStateChange: (event): void => {
                    if (!event.isVisible) {
                      this.showModelMenu = false;
                    }
                  }
                })
              }

              ListItem() {
                if (this.availableEffortSpecs.length >= 2) {
                  Column() {
                    OrbitEffortSlider({
                      sliderOptions: this.availableEffortSpecs,
                      activeEffortSlug: this.resolvedEffortSlug,
                      reducedMotion: this.store.reducedMotion,
                      onCommitEffort: (effort: string): void => {
                        const hostId = this.resolvedHostId();
                        if (hostId.length > 0) {
                          this.selectDefaultEffort(hostId, effort);
                        }
                      },
                      onTriggerHaptic: (preset: OrbitHapticPreset): void => {
                        this.store.triggerHapticPreset(preset);
                      }
                    })
                  }
                  .width('100%')
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_MD,
                    bottom: OrbitTokens.SPACE_MD
                  })
                } else if (this.availableEffortSpecs.length === 1) {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Text($r('app.string.settings_agents_effort_label'))
                      .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .flexShrink(0)
                    Blank()
                    Text(
                      orbitEffortFullLabelResource(
                        this.availableEffortSpecs[0].effort,
                        this.availableEffortSpecs[0].label
                      )
                    )
                      .attributeModifier(
                        orbitTextMeta(
                          orbitEffortTierVisualSpec(this.availableEffortSpecs[0].effort, 0, 1).fgColor,
                          FontWeight.Medium
                        )
                      )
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

            // Installed Providers Catalog on Host (with CLI versions, one-click updates & model refresh)
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_agents_providers_section') })
            }

            if (this.boundProviderCatalogs.length === 0) {
              ListItem() {
                Text($r('app.string.settings_agents_no_catalogs'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
              }
            } else {
              ListItemGroup() {
                ForEach(
                  this.boundProviderCatalogs,
                  (row: AgentsProviderCatalogBinding): void => {
                    ListItem() {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        OrbitProviderBrandIcon({ provider: row.catalog.provider, iconSize: 18 })
                        Column({ space: 2 }) {
                          Row({ space: 6 }) {
                            Text(formatProviderLabel(row.catalog.provider))
                              .attributeModifier(
                                orbitTextSubhead(
                                  this.targetDefaultProvider === row.catalog.provider
                                    ? ORBIT_COLOR.accentPrimary
                                    : ORBIT_COLOR.fgPrimary,
                                  FontWeight.Medium
                                )
                              )
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .flexShrink(1)

                            if (this.targetDefaultProvider === row.catalog.provider) {
                              SymbolGlyph($r('sys.symbol.checkmark'))
                                .fontSize(13)
                                .minFontScale(1)
                                .maxFontScale(1)
                                .fontColor([ORBIT_COLOR.accentPrimary])
                                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                                .accessibilityLevel('no')
                                .flexShrink(0)
                            }
                          }
                          .width('100%')
                          .alignItems(VerticalAlign.Center)
                          if (row.harness !== null && (row.harness.installed_version ?? '').trim().length > 0) {
                            Text(
                              $r(
                                'app.string.settings_agents_version_and_models',
                                (row.harness.installed_version ?? '').trim(),
                                row.catalog.models.length
                              )
                            )
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          } else {
                            Text($r('app.string.settings_agents_model_count', row.catalog.models.length))
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          }
                        }
                        .alignItems(HorizontalAlign.Start)
                        .layoutWeight(1)

                        if (row.harness !== null && row.harness.installed && row.harness.can_update) {
                          Button(
                            this.updatingHarnessId === row.harness.harness_id
                              ? $r('app.string.settings_agents_updating_clis')
                              : $r('app.string.settings_agents_update_cli'),
                            { type: ButtonType.Capsule, controlSize: ControlSize.SMALL, stateEffect: true }
                          )
                            .attributeModifier(
                              orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                            )
                            .controlSize(ControlSize.SMALL)
                            .fontSize(OrbitTokens.FONT_META)
                            .height(OrbitTokens.CONTROL_PILL_SM)
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                            .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
                            .flexShrink(0)
                            .enabled(!this.harnessActionBusy)
                            .accessibilityText($r('app.string.settings_agents_update_cli'))
                            .accessibilityDescription(formatProviderLabel(row.catalog.provider))
                            .onClick((): void => {
                              if (row.harness !== null) {
                                this.updateSingleHarnessAction(row.harness.harness_id, false, row.control);
                              }
                            })
                        }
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
                      .focusable(true)
                      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                      .hoverEffect(HoverEffect.Highlight)
                      .accessibilityGroup(true)
                      .accessibilityRole(AccessibilityRoleType.BUTTON)
                      .accessibilitySelected(this.targetDefaultProvider === row.catalog.provider)
                      .onClick((): void => {
                        if (!this.isAgentsActionActive(row.control)) {
                          return;
                        }
                        this.selectDefaultProvider(row.control.hostId, row.catalog.provider);
                      })
                    }
                  },
                  (row: AgentsProviderCatalogBinding): string =>
                    `prov_${row.control.renderKey}_${row.catalog.provider}_${row.catalog.models.length}_${row.harness !== null ? (row.harness.installed ? 1 : 0) : -1}_${row.harness !== null ? (row.harness.can_update ? 1 : 0) : 0}_${row.harness !== null ? (row.harness.installed_version ?? '') : ''}`
                )

                if (this.hasHiddenUninstalledProviders) {
                  ForEach(
                    this.toggleAllProvidersBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      ListItem() {
                        Button(
                          this.showAllProviders
                            ? $r('app.string.common_hide')
                            : $r('app.string.settings_agents_show_all_providers'),
                          { type: ButtonType.Normal, stateEffect: true }
                        )
                          .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, Color.Transparent))
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                          .padding({
                            left: OrbitTokens.SPACE_LG,
                            right: OrbitTokens.SPACE_LG,
                            top: OrbitTokens.SPACE_SM,
                            bottom: OrbitTokens.SPACE_SM
                          })
                          .accessibilityText(
                            this.showAllProviders
                              ? $r('app.string.common_hide')
                              : $r('app.string.settings_agents_show_all_providers')
                          )
                          .onClick((): void => {
                            if (!this.isAgentsActionActive(ctrl)) {
                              return;
                            }
                            this.showAllProviders = !this.showAllProviders;
                            this.store.triggerHapticPreset('selection');
                          })
                      }
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `prov_all_${ctrl.renderKey}`
                  )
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
            left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
            right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
            top: OrbitTokens.SPACE_XS,
            bottom: 0
          })
          .contentEndOffset(
            this.store.keyboardHeightVp > 0
              ? OrbitTokens.SPACE_MD
              : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
          )
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          .onWillScroll(
            (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
              if (
                (this.store.keyboardHeightVp > 0 || this.store.shellStore.isTextInputFocused) &&
                isUserInitiatedScrollSource(scrollSource) &&
                Math.abs(scrollOffset) > 1
              ) {
                dismissHarmonyKeyboard(this.getUIContext());
              }
            }
          )
          .width('100%')
          .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
          .height('100%')
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_agents_models'))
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
      this.showHostMenu = false;
      this.showProviderMenu = false;
      this.showModelMenu = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.autoRevalidate?.setVisible(false);
    })
  }
}
