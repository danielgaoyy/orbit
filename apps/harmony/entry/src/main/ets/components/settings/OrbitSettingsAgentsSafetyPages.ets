import { LengthMetrics } from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  AcpAgentAvailabilityDto,
  AcpAgentSpecDto,
  CliHarnessStatusDto,
  EffectiveTaskRouteDto,
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  TaskRoutingPolicySnapshotDto,
  formatEffortLabel,
  formatProviderLabel
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitInteractiveRowBg,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitDisclosureChevron,
  OrbitSectionHeader,
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import {
  OrbitPullRefreshController,
  OrbitSettingsControlBinding,
  OrbitSettingsRequestGuard,
  createSettingsControlBinding,
  isSettingsControlBindingActive,
  resolveSettingsDetailSafeLeftVp,
  settleSettingsPullRefreshWork
} from './OrbitSettingsNavModel';

export { OrbitSettingsPermissionsGuardianPage } from './OrbitSettingsPermissionsGuardianPage';
export { OrbitSettingsUsageQuotasPage } from './OrbitSettingsUsageQuotasPage';

interface AgentsModelOptionBinding {
  spec: ProviderModelSpecDto;
  control: OrbitSettingsControlBinding;
}

interface AgentsEffortOptionBinding {
  effort: string;
  control: OrbitSettingsControlBinding;
}

interface AgentsProviderCatalogBinding {
  catalog: ProviderModelCatalogDto;
  harness: CliHarnessStatusDto | null;
  control: OrbitSettingsControlBinding;
}

interface AgentsAcpRowBinding {
  item: AcpAgentAvailabilityDto;
  harness: CliHarnessStatusDto | null;
  control: OrbitSettingsControlBinding;
}

function effortLabelResource(effort: string): ResourceStr {
  const slug = effort.trim().toLowerCase();
  if (slug === 'off') {
    return $r('app.string.effort_off');
  }
  if (slug === 'low') {
    return $r('app.string.effort_low');
  }
  if (slug === 'medium') {
    return $r('app.string.effort_medium');
  }
  if (slug === 'high') {
    return $r('app.string.effort_high');
  }
  if (slug === 'xhigh') {
    return $r('app.string.effort_xhigh');
  }
  if (slug === 'max') {
    return $r('app.string.effort_max');
  }
  if (slug === 'ultra') {
    return $r('app.string.effort_ultra');
  }
  return formatEffortLabel(effort);
}

@ComponentV2
export struct OrbitSettingsAgentsModelsPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private acpAgents: AcpAgentAvailabilityDto[] = [];
  @Local private cliHarnesses: CliHarnessStatusDto[] = [];
  @Local private routingSnapshot: TaskRoutingPolicySnapshotDto | null = null;
  @Local private loadingRegistry: boolean = false;
  @Local private isRefreshing: boolean = false;
  @Local private refreshingModelsNow: boolean = false;
  @Local private updatingAllClis: boolean = false;
  @Local private updatingHarnessId: string = '';
  @Local private pullingRecommended: boolean = false;
  @Local private testingAgentId: string = '';
  @Local private errorText: string = '';
  @Local private showAddCustomAcp: boolean = false;
  @Local private customAcpId: string = '';
  @Local private customAcpName: string = '';
  @Local private customAcpCommand: string = '';
  @Local private customAcpArgs: string = '';
  @Local private customFormError: string = '';
  @Local private savingCustom: boolean = false;
  @Local private showAllProviders: boolean = false;
  @Local private expandedPicker: string = ''; // '' | 'provider' | 'model' | 'effort'
  @Local private visibleEpoch: number = 1;
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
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
  get displayedProviderCatalogs(): ProviderModelCatalogDto[] {
    if (this.showAllProviders) {
      return this.allProviderCatalogs;
    }
    return this.installedProviderCatalogs;
  }

  @Computed
  get selectableDefaultProviders(): ProviderModelCatalogDto[] {
    const installed = this.installedProviderCatalogs;
    if (installed.length > 0) {
      return installed;
    }
    return this.allProviderCatalogs;
  }

  @Computed
  get hasHiddenUninstalledProviders(): boolean {
    return (
      this.hostInstalledProviderIds.length > 0 &&
      this.allProviderCatalogs.length > this.installedProviderCatalogs.length
    );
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

  @Computed get acpInputsBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('acp_inputs')];
  }
  @Computed get acpSaveBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('acp_save')];
  }
  @Computed get expandProviderBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('agent_expand_provider')];
  }
  @Computed get expandModelBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('agent_expand_model')];
  }
  @Computed get expandEffortBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('agent_expand_effort')];
  }
  @Computed get toggleAllProvidersBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('prov_toggle_all')];
  }
  @Computed get acpAddToggleBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('acp_toggle_add')];
  }
  @Computed get refreshModelsBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('agents_refresh_models')];
  }
  @Computed get updateAllClisBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('agents_update_all_clis')];
  }
  @Computed get pullRoutingBindings(): OrbitSettingsControlBinding[] {
    return [this.currentAgentsActionBinding('agents_pull_routing')];
  }

  @Computed
  get hasUpdatableCli(): boolean {
    for (let i = 0; i < this.cliHarnesses.length; i++) {
      if (this.cliHarnesses[i].installed && this.cliHarnesses[i].can_update) {
        return true;
      }
    }
    return false;
  }

  @Computed
  get harnessActionBusy(): boolean {
    return this.refreshingModelsNow || this.updatingAllClis || this.updatingHarnessId.length > 0;
  }

  @Computed
  get previewEffectiveRoutes(): EffectiveTaskRouteDto[] {
    if (this.routingSnapshot === null) {
      return [];
    }
    return this.routingSnapshot.effective_routes.slice(0, 4);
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
  get boundAcpAgents(): AgentsAcpRowBinding[] {
    const control = this.currentAgentsActionBinding('acp');
    const harnessByAcp: Map<string, CliHarnessStatusDto> = new Map<string, CliHarnessStatusDto>();
    for (let i = 0; i < this.cliHarnesses.length; i++) {
      const h = this.cliHarnesses[i];
      const aid = (h.acp_agent_id ?? '').trim();
      if (aid.length > 0) {
        harnessByAcp.set(aid, h);
      }
    }
    const out: AgentsAcpRowBinding[] = [];
    for (let i = 0; i < this.acpAgents.length; i++) {
      const item = this.acpAgents[i];
      out.push({
        item: item,
        harness: harnessByAcp.get(item.spec.id) ?? null,
        control: control
      });
    }
    return out;
  }

  @Computed
  get availableEfforts(): string[] {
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
      const efforts: string[] = [];
      for (let i = 0; i < matched.thinking_options.length; i++) {
        const eff = matched.thinking_options[i].effort.trim();
        if (eff.length > 0 && !efforts.includes(eff)) {
          efforts.push(eff);
        }
      }
      if (efforts.length > 0) {
        return efforts;
      }
    }
    return ['low', 'medium', 'high', 'xhigh'];
  }

  @Computed
  get boundEfforts(): AgentsEffortOptionBinding[] {
    const control = this.currentAgentsActionBinding('agent_effort');
    const efforts = this.availableEfforts;
    const out: AgentsEffortOptionBinding[] = [];
    for (let i = 0; i < efforts.length; i++) {
      out.push({ effort: efforts[i], control: control });
    }
    return out;
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guard.setVisible(true);
    this.loadLocalAcpAgents();
    void this.autoRefreshPageData(false);
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.pullRefreshCtrl.unmount();
    this.loadingRegistry = false;
    this.isRefreshing = false;
    this.refreshingModelsNow = false;
    this.updatingAllClis = false;
    this.updatingHarnessId = '';
    this.pullingRecommended = false;
    this.testingAgentId = '';
    this.savingCustom = false;
    this.showAddCustomAcp = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guard.invalidate(this.resolvedHostId(), 'acp');
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.acpAgents = [];
    this.cliHarnesses = [];
    this.routingSnapshot = null;
    this.refreshingModelsNow = false;
    this.updatingAllClis = false;
    this.updatingHarnessId = '';
    this.pullingRecommended = false;
    this.testingAgentId = '';
    this.loadingRegistry = false;
    this.savingCustom = false;
    this.showAddCustomAcp = false;
    this.showAllProviders = false;
    this.expandedPicker = '';
    this.errorText = '';
    this.customFormError = '';
    if (this.pageMounted && this.pageVisible) {
      this.loadLocalAcpAgents();
      void this.autoRefreshPageData(false);
    }
  }

  private loadLocalAcpAgents(): void {
    if (!this.pageMounted || !this.pageVisible) {
      return;
    }
    const target = this.resolvedHostId();
    if (target.length === 0) {
      this.acpAgents = [];
      return;
    }
    const res = this.store.listAcpAgentsScoped(target);
    if (res.ok && res.data !== null) {
      this.acpAgents = res.data;
    }
  }

  private async refreshAcpRegistryAsync(target: string, showErrors: boolean): Promise<void> {
    if (!this.pageMounted || !this.pageVisible || target.length === 0) {
      return;
    }
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guard.beginLoad(
      target,
      'acp',
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
    this.loadingRegistry = true;
    if (showErrors) {
      this.errorText = '';
    }
    try {
      const res = await this.store.refreshAcpRegistryScoped(target, null);
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        capturedVisibleEpoch !== this.visibleEpoch ||
        !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.loadingRegistry = false;
      if (res.ok && res.data !== null) {
        this.acpAgents = res.data;
        this.errorText = '';
      } else if (showErrors) {
        this.errorText = res.errorDetail;
      }
    } catch (_err) {
      if (
        this.pageMounted &&
        this.pageVisible &&
        capturedVisibleEpoch === this.visibleEpoch &&
        this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.loadingRegistry = false;
      }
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

  private async refreshRoutingSnapshotAsync(target: string): Promise<void> {
    if (!this.pageMounted || !this.pageVisible || target.length === 0) {
      return;
    }
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guard.beginLoad(
      target,
      'task_routing',
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
    const res = await this.store.getTaskRoutingSnapshotScoped(target);
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    if (res.ok && res.data !== null) {
      this.routingSnapshot = res.data;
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
      this.refreshAcpRegistryAsync(target, forceRefresh),
      this.refreshCliHarnessesAsync(target),
      this.refreshRoutingSnapshotAsync(target)
    ]);
  }

  private refreshLatestModelsNow(binding: OrbitSettingsControlBinding): void {
    if (!this.isAgentsActionActive(binding) || binding.hostId.length === 0 || this.harnessActionBusy) {
      return;
    }
    const token = this.guard.beginItemWrite(
      binding.hostId,
      'cli_harnesses',
      'refresh_models',
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.refreshingModelsNow = true;
    this.store.triggerHapticPreset('action');
    this.store.refreshProviderModelsNowScoped(binding.hostId, true).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.refreshingModelsNow = false;
      if (res.ok && res.data !== null) {
        this.store.showToastResource($r('app.string.settings_agents_models_refreshed', res.data.length), false);
        this.store.triggerHapticPreset('success');
        void this.refreshCliHarnessesAsync(binding.hostId);
        void this.refreshRoutingSnapshotAsync(binding.hostId);
      } else {
        const detail = res.errorDetail.trim();
        this.store.showToastResource($r('app.string.settings_agents_cli_update_failed_detail', detail), true, detail);
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private updateAllClisAction(binding: OrbitSettingsControlBinding): void {
    if (!this.isAgentsActionActive(binding) || binding.hostId.length === 0 || this.harnessActionBusy) {
      return;
    }
    const token = this.guard.beginItemWrite(
      binding.hostId,
      'cli_harnesses',
      'update_all',
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.updatingAllClis = true;
    this.store.triggerHapticPreset('action');
    this.store.updateCliHarnessesScoped(binding.hostId, [], true, true).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.updatingAllClis = false;
      if (res.ok && res.data !== null) {
        const report = res.data;
        if (report.failed_count > 0) {
          this.store.showToastResource(
            $r(
              'app.string.settings_agents_cli_update_failed_summary',
              report.upgraded_count,
              report.up_to_date_count,
              report.failed_count
            ),
            true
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
    });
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
    });
  }

  private pullRecommendedRoutingAction(binding: OrbitSettingsControlBinding): void {
    if (!this.isAgentsActionActive(binding) || binding.hostId.length === 0 || this.pullingRecommended) {
      return;
    }
    const token = this.guard.beginItemWrite(
      binding.hostId,
      'task_routing',
      'pull_recommended',
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.pullingRecommended = true;
    this.store.triggerHapticPreset('action');
    this.store.refreshRecommendedTaskRoutingScoped(binding.hostId, null, false).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.pullingRecommended = false;
      if (res.ok && res.data !== null) {
        this.routingSnapshot = res.data;
        const rev = (res.data.recommended_source?.revision ?? 'latest').trim();
        this.store.showToastResource($r('app.string.settings_routing_pull_ok', rev), false);
        this.store.triggerHapticPreset('success');
      } else {
        const detail = res.errorDetail.trim();
        this.store.showToastResource($r('app.string.settings_routing_pull_failed', detail), true, detail);
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private formatEffectiveRouteDetail(route: EffectiveTaskRouteDto): string {
    const parts: string[] = [];
    const prov = (route.resolved_provider ?? '').trim();
    const model = (route.resolved_model ?? '').trim();
    const effort = (route.effort ?? '').trim();
    if (prov.length > 0) {
      parts.push(prov);
    }
    if (model.length > 0) {
      parts.push(model);
    }
    if (effort.length > 0) {
      parts.push(effort);
    }
    return parts.join(' · ');
  }

  private handlePullRefresh(): void {
    const scope = `${this.resolvedHostId()}::agents_models::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.autoRefreshPageData(true);
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private selectDefaultProvider(hostId: string, provider: string): void {
    this.store.setHostDefaultProvider(hostId, provider);
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.store.reducedMotion,
      (): void => {
        if (this.expandedPicker === 'provider') {
          this.expandedPicker = '';
        }
      }
    );
  }

  private selectDefaultModel(hostId: string, modelId: string): void {
    this.store.setHostDefaultModel(hostId, modelId);
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.store.reducedMotion,
      (): void => {
        if (this.expandedPicker === 'model') {
          this.expandedPicker = '';
        }
      }
    );
  }

  private selectDefaultEffort(hostId: string, effort: string): void {
    this.store.setHostDefaultEffort(hostId, effort);
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.store.reducedMotion,
      (): void => {
        if (this.expandedPicker === 'effort') {
          this.expandedPicker = '';
        }
      }
    );
  }

  private testAcpAgent(agentId: string, binding: OrbitSettingsControlBinding): void {
    if (!this.isAgentsActionActive(binding) || binding.hostId.length === 0 || this.testingAgentId.length > 0) {
      return;
    }
    const token = this.guard.beginItemWrite(
      binding.hostId,
      'acp',
      `test:${agentId}`,
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.testingAgentId = agentId;
    this.store.triggerHapticPreset('action');
    this.store.testAcpAgentScoped(binding.hostId, agentId, null).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.testingAgentId = '';
      if (res.ok && res.data !== null) {
        if (res.data.ok) {
          this.store.showToastResource(
            $r('app.string.settings_acp_test_ok', res.data.agent_id, res.data.latency_ms ?? 0),
            false
          );
          this.store.triggerHapticPreset('success');
        } else {
          const detail = (res.data.error ?? '').trim();
          if (detail.length > 0) {
            this.store.showToastResource(
              $r('app.string.settings_acp_test_failed_detail', res.data.agent_id, detail),
              true,
              detail
            );
          } else {
            this.store.showToastResource($r('app.string.settings_acp_test_failed', res.data.agent_id), true);
          }
          this.store.triggerHapticPreset('warning');
        }
      } else {
        const errMsg = res.errorDetail.trim();
        if (errMsg.length > 0) {
          this.store.showToastResource(
            $r('app.string.settings_acp_test_failed_detail', agentId, errMsg),
            true,
            errMsg
          );
        } else {
          this.store.showToastResource($r('app.string.settings_acp_test_failed', agentId), true);
        }
        this.store.triggerHapticPreset('warning');
      }
    }).catch((_err: Object): void => {
      if (
        this.pageMounted &&
        this.testingAgentId === agentId &&
        this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.testingAgentId = '';
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private saveCustomAcpAgent(binding: OrbitSettingsControlBinding): void {
    if (!this.isAgentsActionActive(binding)) {
      return;
    }
    const target = binding.hostId;
    const id = this.customAcpId.trim();
    const name = this.customAcpName.trim();
    const cmd = this.customAcpCommand.trim();
    if (target.length === 0 || id.length === 0 || name.length === 0 || cmd.length === 0 || this.savingCustom) {
      return;
    }
    const args = this.customAcpArgs.trim().length > 0
      ? this.customAcpArgs.trim().split(/\s+/).filter((s: string): boolean => s.length > 0)
      : [];
    const spec: AcpAgentSpecDto = {
      id: id,
      name: name,
      description: '',
      command: cmd,
      args: args,
      env: {},
      source: 'custom',
      enabled: true
    };
    const token = this.guard.beginItemWrite(
      target,
      'acp',
      `save:${id}`,
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.savingCustom = true;
    this.customFormError = '';
    this.store.upsertCustomAcpAgentScoped(target, spec).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.savingCustom = false;
      if (res.ok && res.data !== null) {
        this.acpAgents = res.data;
        this.showAddCustomAcp = false;
        this.customAcpId = '';
        this.customAcpName = '';
        this.customAcpCommand = '';
        this.customAcpArgs = '';
        this.customFormError = '';
        this.store.showToastResource($r('app.string.settings_acp_saved_toast'), false);
        this.store.triggerHapticPreset('success');
      } else {
        this.customFormError = res.errorDetail;
        this.store.triggerHapticPreset('warning');
      }
    }).catch((_err: Object): void => {
      if (
        this.pageMounted &&
        this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.savingCustom = false;
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private confirmDeleteCustomAcpAgent(
    agentId: string,
    agentName: string,
    binding: OrbitSettingsControlBinding
  ): void {
    if (!this.isAgentsActionActive(binding) || binding.hostId.length === 0) {
      return;
    }
    const displayLabel = agentName.trim().length > 0 ? agentName.trim() : agentId;
    this.getUIContext().showAlertDialog({
      title: $r('app.string.settings_acp_delete_confirm_title', displayLabel),
      message: $r('app.string.settings_acp_delete_confirm_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.deleteCustomAcpAgent(agentId, binding);
        }
      }
    });
  }

  private deleteCustomAcpAgent(agentId: string, binding: OrbitSettingsControlBinding): void {
    if (!this.isAgentsActionActive(binding) || binding.hostId.length === 0) {
      return;
    }
    const token = this.guard.beginItemWrite(
      binding.hostId,
      'acp',
      `del:${agentId}`,
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.store.deleteCustomAcpAgentScoped(binding.hostId, agentId).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      if (res.ok && res.data !== null) {
        this.acpAgents = res.data;
        this.store.showToastResource($r('app.string.settings_acp_deleted_toast'), false);
        this.store.triggerHapticPreset('warning');
      } else {
        this.errorText = res.errorDetail;
        this.store.triggerHapticPreset('warning');
      }
    }).catch((_err: Object): void => {
      if (
        this.pageMounted &&
        this.pageVisible &&
        this.guard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  @Builder
  private renderCreateAcpButton() {
    ForEach(
      this.acpAddToggleBindings,
      (ctrl: OrbitSettingsControlBinding): void => {
        Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
          )
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
          .enabled(ctrl.hostId.length > 0)
          .accessibilityText($r('app.string.settings_acp_add_custom'))
          .onClick((): void => {
            if (!this.isAgentsActionActive(ctrl)) {
              return;
            }
            this.customFormError = '';
            this.showAddCustomAcp = true;
            this.store.triggerHapticPreset('selection');
          })
      },
      (ctrl: OrbitSettingsControlBinding): string => `acp_add_t_${ctrl.renderKey}`
    )
  }

  @Builder
  private renderAddCustomAcpSheet() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.settings_acp_add_custom'),
        onClose: (): void => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.showAddCustomAcp = false;
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.customFormError.length > 0) {
            Text(this.customFormError)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_MD)
          }

          ForEach(
            this.acpInputsBindings,
            (ctrl: OrbitSettingsControlBinding): void => {
              Column({ space: OrbitTokens.SPACE_SM }) {
                TextInput({
                  placeholder: $r('app.string.settings_acp_id_placeholder'),
                  text: this.customAcpId
                })
                  .attributeModifier(
                    orbitInputMono(
                      ORBIT_COLOR.fgPrimary,
                      ORBIT_COLOR.fgMuted,
                      ORBIT_COLOR.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_acp_id_input_a11y'))
                  .onChange((v: string): void => {
                    if (!this.isAgentsActionActive(ctrl)) {
                      return;
                    }
                    this.customAcpId = v;
                  })

                TextInput({
                  placeholder: $r('app.string.settings_acp_name_placeholder'),
                  text: this.customAcpName
                })
                  .attributeModifier(
                    orbitInputSubhead(
                      ORBIT_COLOR.fgPrimary,
                      ORBIT_COLOR.fgMuted,
                      ORBIT_COLOR.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_acp_name_input_a11y'))
                  .onChange((v: string): void => {
                    if (!this.isAgentsActionActive(ctrl)) {
                      return;
                    }
                    this.customAcpName = v;
                  })

                TextInput({
                  placeholder: $r('app.string.settings_acp_cmd_placeholder'),
                  text: this.customAcpCommand
                })
                  .attributeModifier(
                    orbitInputMono(
                      ORBIT_COLOR.fgPrimary,
                      ORBIT_COLOR.fgMuted,
                      ORBIT_COLOR.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_acp_cmd_input_a11y'))
                  .onChange((v: string): void => {
                    if (!this.isAgentsActionActive(ctrl)) {
                      return;
                    }
                    this.customAcpCommand = v;
                  })

                TextInput({
                  placeholder: $r('app.string.settings_acp_args_placeholder'),
                  text: this.customAcpArgs
                })
                  .attributeModifier(
                    orbitInputMono(
                      ORBIT_COLOR.fgPrimary,
                      ORBIT_COLOR.fgMuted,
                      ORBIT_COLOR.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_acp_args_input_a11y'))
                  .onChange((v: string): void => {
                    if (!this.isAgentsActionActive(ctrl)) {
                      return;
                    }
                    this.customAcpArgs = v;
                  })
              }
              .width('100%')
            },
            (ctrl: OrbitSettingsControlBinding): string => `acp_in_${ctrl.renderKey}`
          )

          ForEach(
            this.acpSaveBindings,
            (ctrl: OrbitSettingsControlBinding): void => {
              Button($r('app.string.action_save'), { type: ButtonType.Normal, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                )
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .enabled(
                  !this.savingCustom &&
                  this.customAcpId.trim().length > 0 &&
                  this.customAcpName.trim().length > 0 &&
                  this.customAcpCommand.trim().length > 0
                )
                .opacity(
                  !this.savingCustom &&
                  this.customAcpId.trim().length > 0 &&
                  this.customAcpName.trim().length > 0 &&
                  this.customAcpCommand.trim().length > 0
                    ? 1.0
                    : 0.45
                )
                .accessibilityText($r('app.string.action_save'))
                .onClick((): void => {
                  if (!this.isAgentsActionActive(ctrl)) {
                    return;
                  }
                  dismissHarmonyKeyboard(this.getUIContext());
                  this.saveCustomAcpAgent(ctrl);
                })
            },
            (ctrl: OrbitSettingsControlBinding): string => `acp_save_${ctrl.renderKey}`
          )
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_MD,
          bottom: this.store.keyboardHeightVp > 0
            ? this.store.keyboardHeightVp + OrbitTokens.SPACE_LG
            : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.isRefreshing }) {
          List({ space: OrbitTokens.SPACE_MD }) {
            // Default Composer Provider / Model / Effort (all 3 rows consistently interactive)
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_agents_defaults_section'), isFirst: true })
            }

            ListItemGroup() {
              ListItem() {
                Column({ space: OrbitTokens.SPACE_SM }) {
                  ForEach(
                    this.expandProviderBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Text($r('app.string.settings_agents_provider_label'))
                          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .flexShrink(0)
                        Blank()
                        OrbitProviderBrandIcon({ provider: this.targetDefaultProvider, iconSize: 15 })
                        Text(formatProviderLabel(this.targetDefaultProvider))
                          .attributeModifier(orbitTextMono(ORBIT_COLOR.accentPrimary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .flexShrink(1)
                          .constraintSize({ maxWidth: '50%' })
                        OrbitDisclosureChevron({
                          expanded: this.expandedPicker === 'provider',
                          iconSize: 12,
                          slotSize: 16,
                          iconColor: ORBIT_COLOR.fgMuted
                        })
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
                      .accessibilityStateDescription(
                        this.expandedPicker === 'provider'
                          ? $r('app.string.action_collapse')
                          : $r('app.string.action_expand')
                      )
                      .onClick((): void => {
                        if (!this.isAgentsActionActive(ctrl)) {
                          return;
                        }
                        OrbitTheme.animateDisclosure(
                          this.getUIContext(),
                          this.store.reducedMotion,
                          (): void => {
                            this.expandedPicker = this.expandedPicker === 'provider' ? '' : 'provider';
                          }
                        );
                        this.store.triggerHapticPreset('selection');
                      })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `ag_exp_p_${ctrl.renderKey}`
                  )

                  if (this.expandedPicker === 'provider') {
                    Column({ space: OrbitTokens.SPACE_XS }) {
                      if (this.boundSelectableProviders.length === 0) {
                        Text($r('app.string.settings_agents_no_providers'))
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, bottom: OrbitTokens.SPACE_SM })
                      } else {
                        ForEach(
                          this.boundSelectableProviders,
                          (row: AgentsProviderCatalogBinding): void => {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              OrbitProviderBrandIcon({ provider: row.catalog.provider, iconSize: 16 })
                              Text(formatProviderLabel(row.catalog.provider))
                                .attributeModifier(
                                  orbitTextMeta(
                                    this.targetDefaultProvider === row.catalog.provider
                                      ? ORBIT_COLOR.accentPrimary
                                      : ORBIT_COLOR.fgPrimary,
                                    this.targetDefaultProvider === row.catalog.provider
                                      ? FontWeight.Medium
                                      : FontWeight.Regular
                                  )
                                )
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .layoutWeight(1)
                              if (this.targetDefaultProvider === row.catalog.provider) {
                                SymbolGlyph($r('sys.symbol.checkmark'))
                                  .fontSize(14)
                                  .minFontScale(1)
                                  .maxFontScale(1)
                                  .fontColor([ORBIT_COLOR.accentPrimary])
                                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                                  .accessibilityLevel('no')
                                  .flexShrink(0)
                              }
                            }
                            .width('100%')
                            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                            .padding({
                              left: OrbitTokens.SPACE_SM,
                              right: OrbitTokens.SPACE_SM,
                              top: OrbitTokens.SPACE_SM,
                              bottom: OrbitTokens.SPACE_SM
                            })
                            .alignItems(VerticalAlign.Center)
                            .borderRadius(OrbitTokens.RADIUS_SM)
                            .focusable(true)
                            .attributeModifier(
                              orbitInteractiveRowBg(
                                this.targetDefaultProvider === row.catalog.provider
                                  ? ORBIT_COLOR.subtleSurface
                                  : Color.Transparent,
                                ORBIT_COLOR.headerBtnPressed
                              )
                            )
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
                          },
                          (row: AgentsProviderCatalogBinding): string => `popt_${row.control.renderKey}_${row.catalog.provider}`
                        )
                      }
                    }
                    .width('100%')
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
                    .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))
                  }
                }
                .width('100%')
                .clip(true)
              }

              ListItem() {
                Column({ space: OrbitTokens.SPACE_SM }) {
                  ForEach(
                    this.expandModelBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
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
                          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .flexShrink(1)
                          .constraintSize({ maxWidth: '58%' })
                        OrbitDisclosureChevron({
                          expanded: this.expandedPicker === 'model',
                          iconSize: 12,
                          slotSize: 16,
                          iconColor: ORBIT_COLOR.fgMuted
                        })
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
                      .accessibilityStateDescription(
                        this.expandedPicker === 'model'
                          ? $r('app.string.action_collapse')
                          : $r('app.string.action_expand')
                      )
                      .onClick((): void => {
                        if (!this.isAgentsActionActive(ctrl)) {
                          return;
                        }
                        OrbitTheme.animateDisclosure(
                          this.getUIContext(),
                          this.store.reducedMotion,
                          (): void => {
                            this.expandedPicker = this.expandedPicker === 'model' ? '' : 'model';
                          }
                        );
                        this.store.triggerHapticPreset('selection');
                      })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `ag_exp_m_${ctrl.renderKey}`
                  )

                  if (this.expandedPicker === 'model') {
                    Column({ space: OrbitTokens.SPACE_XS }) {
                      if (this.activeProviderModels.length === 0) {
                        Text($r('app.string.settings_agents_no_models'))
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, bottom: OrbitTokens.SPACE_SM })
                      } else {
                        ForEach(
                          this.boundProviderModels,
                          (row: AgentsModelOptionBinding): void => {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              Text(row.spec.label || row.spec.id)
                                .attributeModifier(
                                  orbitTextMeta(
                                    this.targetDefaultModel === row.spec.id
                                      ? ORBIT_COLOR.accentPrimary
                                      : ORBIT_COLOR.fgPrimary,
                                    this.targetDefaultModel === row.spec.id ? FontWeight.Medium : FontWeight.Regular
                                  )
                                )
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .layoutWeight(1)
                              if (this.targetDefaultModel === row.spec.id) {
                                SymbolGlyph($r('sys.symbol.checkmark'))
                                  .fontSize(14)
                                  .minFontScale(1)
                                  .maxFontScale(1)
                                  .fontColor([ORBIT_COLOR.accentPrimary])
                                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                                  .accessibilityLevel('no')
                                  .flexShrink(0)
                              }
                            }
                            .width('100%')
                            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                            .padding({
                              left: OrbitTokens.SPACE_SM,
                              right: OrbitTokens.SPACE_SM,
                              top: OrbitTokens.SPACE_SM,
                              bottom: OrbitTokens.SPACE_SM
                            })
                            .alignItems(VerticalAlign.Center)
                            .borderRadius(OrbitTokens.RADIUS_SM)
                            .focusable(true)
                            .attributeModifier(
                              orbitInteractiveRowBg(
                                this.targetDefaultModel === row.spec.id
                                  ? ORBIT_COLOR.subtleSurface
                                  : Color.Transparent,
                                ORBIT_COLOR.headerBtnPressed
                              )
                            )
                            .hoverEffect(HoverEffect.Highlight)
                            .accessibilityGroup(true)
                            .accessibilityRole(AccessibilityRoleType.BUTTON)
                            .accessibilitySelected(this.targetDefaultModel === row.spec.id)
                            .onClick((): void => {
                              if (!this.isAgentsActionActive(row.control)) {
                                return;
                              }
                              this.selectDefaultModel(row.control.hostId, row.spec.id);
                            })
                          },
                          (row: AgentsModelOptionBinding): string => `mopt_${row.control.renderKey}_${row.spec.id}`
                        )
                      }
                    }
                    .width('100%')
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
                    .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))
                  }
                }
                .width('100%')
                .clip(true)
              }

              ListItem() {
                Column({ space: OrbitTokens.SPACE_SM }) {
                  ForEach(
                    this.expandEffortBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Text($r('app.string.settings_agents_effort_label'))
                          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .flexShrink(0)
                        Blank()
                        Text(
                          this.targetDefaultEffort.length > 0
                            ? effortLabelResource(this.targetDefaultEffort)
                            : $r('app.string.common_default')
                        )
                          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .flexShrink(1)
                        OrbitDisclosureChevron({
                          expanded: this.expandedPicker === 'effort',
                          iconSize: 12,
                          slotSize: 16,
                          iconColor: ORBIT_COLOR.fgMuted
                        })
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
                      .accessibilityDescription($r('app.string.settings_agents_select_effort_hint'))
                      .accessibilityStateDescription(
                        this.expandedPicker === 'effort'
                          ? $r('app.string.action_collapse')
                          : $r('app.string.action_expand')
                      )
                      .onClick((): void => {
                        if (!this.isAgentsActionActive(ctrl)) {
                          return;
                        }
                        OrbitTheme.animateDisclosure(
                          this.getUIContext(),
                          this.store.reducedMotion,
                          (): void => {
                            this.expandedPicker = this.expandedPicker === 'effort' ? '' : 'effort';
                          }
                        );
                        this.store.triggerHapticPreset('selection');
                      })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `ag_exp_e_${ctrl.renderKey}`
                  )

                  if (this.expandedPicker === 'effort') {
                    Scroll() {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        ForEach(
                          this.boundEfforts,
                          (row: AgentsEffortOptionBinding): void => {
                            Button(effortLabelResource(row.effort), { type: ButtonType.Capsule, stateEffect: true })
                              .attributeModifier(
                                orbitButtonMeta(
                                  this.targetDefaultEffort === row.effort
                                    ? ORBIT_COLOR.onAccent
                                    : ORBIT_COLOR.fgSecondary,
                                  this.targetDefaultEffort === row.effort
                                    ? ORBIT_COLOR.accentPrimaryFill
                                    : ORBIT_COLOR.subtleSurface
                                )
                              )
                              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                              .padding({
                                left: OrbitTokens.SPACE_MD,
                                right: OrbitTokens.SPACE_MD,
                                top: 6,
                                bottom: 6
                              })
                              .accessibilitySelected(this.targetDefaultEffort === row.effort)
                              .onClick((): void => {
                                if (!this.isAgentsActionActive(row.control)) {
                                  return;
                                }
                                this.selectDefaultEffort(row.control.hostId, row.effort);
                              })
                          },
                          (row: AgentsEffortOptionBinding): string => `eff_${row.control.renderKey}_${row.effort}`
                        )
                      }
                      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, bottom: OrbitTokens.SPACE_SM })
                    }
                    .align(Alignment.Start)
                    .scrollable(ScrollDirection.Horizontal)
                    .scrollBar(BarState.Off)
                    .width('100%')
                    .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))
                  }
                }
                .width('100%')
                .clip(true)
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

            ListItem() {
              Flex({
                wrap: FlexWrap.Wrap,
                alignItems: ItemAlign.Center,
                space: {
                  main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
                  cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
                }
              }) {
                ForEach(
                  this.refreshModelsBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    Button(
                      this.refreshingModelsNow
                        ? $r('app.string.settings_agents_refreshing_models')
                        : $r('app.string.settings_agents_refresh_models'),
                      { type: ButtonType.Capsule, stateEffect: true }
                    )
                      .attributeModifier(
                        orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                      )
                      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                      .enabled(ctrl.hostId.length > 0 && !this.harnessActionBusy)
                      .accessibilityText($r('app.string.settings_agents_refresh_models'))
                      .onClick((): void => {
                        this.refreshLatestModelsNow(ctrl);
                      })
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `ag_ref_m_${ctrl.renderKey}`
                )

                if (this.hasUpdatableCli) {
                  ForEach(
                    this.updateAllClisBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      Button(
                        this.updatingAllClis
                          ? $r('app.string.settings_agents_updating_clis')
                          : $r('app.string.settings_agents_update_all_clis'),
                        { type: ButtonType.Capsule, stateEffect: true }
                      )
                        .attributeModifier(
                          orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                        )
                        .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                        .enabled(ctrl.hostId.length > 0 && !this.harnessActionBusy)
                        .accessibilityText($r('app.string.settings_agents_update_all_clis'))
                        .onClick((): void => {
                          this.updateAllClisAction(ctrl);
                        })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `ag_upd_all_${ctrl.renderKey}`
                  )
                }
              }
              .width('100%')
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
                          Text(formatProviderLabel(row.catalog.provider))
                            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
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
                            this.updatingAllClis || this.updatingHarnessId === row.harness.harness_id
                              ? $r('app.string.settings_agents_updating_clis')
                              : $r('app.string.settings_agents_update_cli'),
                            { type: ButtonType.Capsule, stateEffect: true }
                          )
                            .attributeModifier(
                              orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                            )
                            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 4, bottom: 4 })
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

                        if (this.targetDefaultProvider === row.catalog.provider) {
                          SymbolGlyph($r('sys.symbol.checkmark'))
                            .fontSize(15)
                            .minFontScale(1)
                            .maxFontScale(1)
                            .fontColor([ORBIT_COLOR.accentPrimary])
                            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                            .accessibilityLevel('no')
                            .flexShrink(0)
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
                  (row: AgentsProviderCatalogBinding): string => `prov_${row.control.renderKey}_${row.catalog.provider}`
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

            // Recommended Sub-Agent Task Routing (one-click pull latest)
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_routing_section') })
            }

            ListItemGroup() {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Column({ space: 2 }) {
                    Text($r('app.string.settings_routing_recommended_title'))
                      .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })

                    if (
                      this.routingSnapshot !== null &&
                      this.routingSnapshot.recommended_source !== undefined &&
                      this.routingSnapshot.recommended_source !== null
                    ) {
                      Text(
                        this.routingSnapshot.recommended_source.source === 'remote'
                          ? $r(
                            'app.string.settings_routing_source_remote',
                            this.routingSnapshot.recommended_source.revision
                          )
                          : $r(
                            'app.string.settings_routing_source_builtin',
                            this.routingSnapshot.recommended_source.revision
                          )
                      )
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    } else {
                      Text($r('app.string.settings_routing_recommended_desc'))
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(2)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  ForEach(
                    this.pullRoutingBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      Button(
                        this.pullingRecommended
                          ? $r('app.string.settings_routing_pulling')
                          : $r('app.string.settings_routing_pull_latest'),
                        { type: ButtonType.Capsule, stateEffect: true }
                      )
                        .attributeModifier(
                          orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                        )
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                        .flexShrink(0)
                        .enabled(ctrl.hostId.length > 0 && !this.pullingRecommended)
                        .accessibilityText($r('app.string.settings_routing_pull_latest'))
                        .onClick((): void => {
                          this.pullRecommendedRoutingAction(ctrl);
                        })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `ag_pull_rt_${ctrl.renderKey}`
                  )
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .alignItems(VerticalAlign.Center)
              }

              ForEach(
                this.previewEffectiveRoutes,
                (route: EffectiveTaskRouteDto): void => {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text(route.role_label)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ maxWidth: '45%' })
                        .flexShrink(0)
                      Text(this.formatEffectiveRouteDetail(route))
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .textAlign(TextAlign.End)
                        .constraintSize({ minWidth: 0 })
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .alignItems(VerticalAlign.Center)
                  }
                },
                (route: EffectiveTaskRouteDto): string => `rt_prev_${route.role}`
              )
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

            // ACP Registry (refresh via pull-to-refresh; create via bindSheet; test result via Toast)
            ListItem() {
              OrbitSectionHeader({
                title: $r('app.string.settings_acp_registry_section'),
                trailing: (): void => {
                  this.renderCreateAcpButton();
                }
              })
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

            if (this.loadingRegistry && this.acpAgents.length === 0) {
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
            } else if (this.acpAgents.length === 0) {
              ListItem() {
                Text($r('app.string.settings_acp_empty'))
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
                  this.boundAcpAgents,
                  (row: AgentsAcpRowBinding): void => {
                    ListItem() {
                      if (row.item.spec.source === 'custom') {
                        Column({ space: OrbitTokens.SPACE_SM }) {
                          Column({ space: 2 }) {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              Text(row.item.spec.name)
                                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .layoutWeight(1)
                              Text(
                                row.item.installed
                                  ? $r('app.string.settings_acp_installed')
                                  : $r('app.string.settings_acp_not_installed')
                              )
                                .attributeModifier(
                                  orbitTextMeta(
                                    row.item.installed ? ORBIT_COLOR.statusDirect : ORBIT_COLOR.fgMuted
                                  )
                                )
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .flexShrink(0)
                            }
                            .width('100%')
                            .alignItems(VerticalAlign.Center)

                            Text(`${row.item.spec.command}${row.item.spec.args.length > 0 ? ' ' + row.item.spec.args.join(' ') : ''}`)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .ellipsisMode(EllipsisMode.CENTER)
                              .width('100%')
                          }
                          .alignItems(HorizontalAlign.Start)
                          .width('100%')

                          Flex({
                            wrap: FlexWrap.Wrap,
                            justifyContent: FlexAlign.End,
                            alignItems: ItemAlign.Center,
                            space: {
                              main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
                              cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
                            }
                          }) {
                            if (row.harness !== null && row.harness.installed && row.harness.can_update) {
                              Button(
                                this.updatingAllClis || this.updatingHarnessId === row.harness.harness_id
                                  ? $r('app.string.settings_agents_updating_clis')
                                  : $r('app.string.settings_agents_update_cli'),
                                { type: ButtonType.Capsule, stateEffect: true }
                              )
                                .attributeModifier(
                                  orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                                )
                                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                                .enabled(!this.harnessActionBusy)
                                .accessibilityText($r('app.string.settings_agents_update_cli'))
                                .accessibilityDescription(row.item.spec.name)
                                .onClick((): void => {
                                  if (row.harness !== null) {
                                    this.updateSingleHarnessAction(row.harness.harness_id, true, row.control);
                                  }
                                })
                            }

                            Button($r('app.string.settings_acp_test_btn'), { type: ButtonType.Capsule, stateEffect: true })
                              .attributeModifier(
                                orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                              )
                              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                              .enabled(this.testingAgentId.length === 0)
                              .accessibilityText($r('app.string.settings_acp_test_btn'))
                              .accessibilityDescription(row.item.spec.name)
                              .onClick((): void => {
                                this.testAcpAgent(row.item.spec.id, row.control);
                              })

                            Button($r('app.string.action_delete'), { type: ButtonType.Capsule, stateEffect: true })
                              .attributeModifier(
                                orbitButtonMeta(ORBIT_COLOR.statusDanger, ORBIT_COLOR.subtleSurface)
                              )
                              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                              .accessibilityText($r('app.string.action_delete'))
                              .accessibilityDescription(row.item.spec.name)
                              .onClick((): void => {
                                this.confirmDeleteCustomAcpAgent(
                                  row.item.spec.id,
                                  row.item.spec.name,
                                  row.control
                                );
                              })
                          }
                          .width('100%')
                        }
                        .width('100%')
                        .padding(OrbitTokens.SPACE_LG)
                        .alignItems(HorizontalAlign.Start)
                      } else {
                        Column({ space: OrbitTokens.SPACE_SM }) {
                          Column({ space: 2 }) {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              Text(row.item.spec.name)
                                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .constraintSize({ minWidth: 0 })
                                .layoutWeight(1)
                              Text(
                                row.item.installed
                                  ? $r('app.string.settings_acp_installed')
                                  : $r('app.string.settings_acp_not_installed')
                              )
                                .attributeModifier(
                                  orbitTextMeta(
                                    row.item.installed ? ORBIT_COLOR.statusDirect : ORBIT_COLOR.fgMuted
                                  )
                                )
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .flexShrink(0)
                            }
                            .width('100%')
                            .justifyContent(FlexAlign.Start)
                            .alignItems(VerticalAlign.Center)
                            .clip(true)

                            Text(`${row.item.spec.command}${row.item.spec.args.length > 0 ? ' ' + row.item.spec.args.join(' ') : ''}`)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .ellipsisMode(EllipsisMode.CENTER)
                              .width('100%')
                          }
                          .alignItems(HorizontalAlign.Start)
                          .width('100%')

                          Flex({
                            wrap: FlexWrap.Wrap,
                            justifyContent: FlexAlign.End,
                            alignItems: ItemAlign.Center,
                            space: {
                              main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
                              cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
                            }
                          }) {
                            if (row.harness !== null && row.harness.installed && row.harness.can_update) {
                              Button(
                                this.updatingAllClis || this.updatingHarnessId === row.harness.harness_id
                                  ? $r('app.string.settings_agents_updating_clis')
                                  : $r('app.string.settings_agents_update_cli'),
                                { type: ButtonType.Capsule, stateEffect: true }
                              )
                                .attributeModifier(
                                  orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                                )
                                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                                .enabled(!this.harnessActionBusy)
                                .accessibilityText($r('app.string.settings_agents_update_cli'))
                                .accessibilityDescription(row.item.spec.name)
                                .onClick((): void => {
                                  if (row.harness !== null) {
                                    this.updateSingleHarnessAction(row.harness.harness_id, true, row.control);
                                  }
                                })
                            }

                            Button($r('app.string.settings_acp_test_btn'), { type: ButtonType.Capsule, stateEffect: true })
                              .attributeModifier(
                                orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                              )
                              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                              .enabled(this.testingAgentId.length === 0)
                              .accessibilityText($r('app.string.settings_acp_test_btn'))
                              .accessibilityDescription(row.item.spec.name)
                              .onClick((): void => {
                                this.testAcpAgent(row.item.spec.id, row.control);
                              })
                          }
                          .width('100%')
                        }
                        .width('100%')
                        .padding(OrbitTokens.SPACE_LG)
                        .alignItems(HorizontalAlign.Start)
                      }
                    }
                  },
                  (row: AgentsAcpRowBinding): string => `acp_${row.control.renderKey}_${row.item.spec.id}`
                )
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
            bottom: this.store.keyboardHeightVp > 0
              ? OrbitTokens.SPACE_MD
              : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
          })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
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
      .bindSheet($$this.showAddCustomAcp, this.renderAddCustomAcpSheet(), {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        dragBar: true,
        showClose: false,
        radius: { topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 },
        keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
        backgroundColor: ORBIT_COLOR.groupedCanvas,
        onWillDismiss: (action: DismissSheetAction): void => {
          if (action.reason === DismissReason.PRESS_BACK && this.store.keyboardHeightVp > 0) {
            dismissHarmonyKeyboard(this.getUIContext());
            return;
          }
          dismissHarmonyKeyboard(this.getUIContext());
          action.dismiss();
        }
      })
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
        this.loadLocalAcpAgents();
        void this.autoRefreshPageData(false);
      }
    })
    .onHidden(() => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.loadingRegistry = false;
      this.testingAgentId = '';
      this.savingCustom = false;
      this.showAddCustomAcp = false;
    })
  }
}
