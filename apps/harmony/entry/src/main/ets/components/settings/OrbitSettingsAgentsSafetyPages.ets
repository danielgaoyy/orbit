import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  AcpAgentAvailabilityDto,
  AcpAgentSpecDto,
  GuardianPolicyConfigDto,
  PermissionRuleRecordDto,
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  ProviderQuotaDto,
  QuotaDepletionForecastDto,
  QuotaWindowDto,
  UpsertPermissionRuleInputDto,
  UsageDailyPointDto,
  UsageInsightsSnapshotDto,
  UsageModelBreakdownDto,
  UsageProjectBreakdownDto,
  basenameOfPath,
  formatEffortLabel,
  formatProviderLabel,
  formatQuotaResetCountdown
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
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
  orbitSpanMetaFont,
  orbitSwitchPointColor,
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
  ORBIT_USAGE_PERIOD_DAYS,
  OrbitPullRefreshController,
  OrbitSettingsControlBinding,
  OrbitSettingsRequestGuard,
  createSettingsControlBinding,
  isSettingsControlBindingActive,
  settleSettingsPullRefreshWork
} from './OrbitSettingsNavModel';

const GUARDIAN_RISK_LEVELS: string[] = ['low', 'medium'];
const RULE_TOOL_KINDS: string[] = ['shell', 'file_write', 'file_read', 'mcp_tool', 'network', 'any'];
const RULE_DECISIONS: string[] = ['allow', 'deny'];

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
  control: OrbitSettingsControlBinding;
}

interface AgentsAcpRowBinding {
  item: AcpAgentAvailabilityDto;
  control: OrbitSettingsControlBinding;
}

interface PermissionRuleRowBinding {
  rule: PermissionRuleRecordDto;
  control: OrbitSettingsControlBinding;
}

interface PermStringOptionBinding {
  value: string;
  control: OrbitSettingsControlBinding;
}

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

function defaultPatternKindForRuleTool(toolKind: string): string {
  if (toolKind === 'shell') {
    return 'command_prefix';
  }
  if (toolKind === 'file_write' || toolKind === 'file_read') {
    return 'path_glob';
  }
  return 'tool_name';
}

@ComponentV2
export struct OrbitSettingsAgentsModelsPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private acpAgents: AcpAgentAvailabilityDto[] = [];
  @Local private loadingRegistry: boolean = false;
  @Local private isRefreshing: boolean = false;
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
      out.push({ catalog: cats[i], control: control });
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
    const out: AgentsProviderCatalogBinding[] = [];
    for (let i = 0; i < cats.length; i++) {
      out.push({ catalog: cats[i], control: control });
    }
    return out;
  }

  @Computed
  get boundAcpAgents(): AgentsAcpRowBinding[] {
    const control = this.currentAgentsActionBinding('acp');
    const out: AgentsAcpRowBinding[] = [];
    for (let i = 0; i < this.acpAgents.length; i++) {
      out.push({ item: this.acpAgents[i], control: control });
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
      this.refreshAcpRegistryAsync(target, forceRefresh)
    ]);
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

            // Installed Providers Catalog on Host (refresh moved to full-page pull-to-refresh)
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
                          Text(formatProviderLabel(row.catalog.provider))
                            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          Text($r('app.string.settings_agents_model_count', row.catalog.models.length))
                            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                            .fontFeature('"tnum" 1')
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                        }
                        .alignItems(HorizontalAlign.Start)
                        .layoutWeight(1)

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

                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Button($r('app.string.settings_acp_test_btn'), { type: ButtonType.Capsule, stateEffect: true })
                              .attributeModifier(
                                orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                              )
                              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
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
                              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                              .accessibilityText($r('app.string.action_delete'))
                              .accessibilityDescription(row.item.spec.name)
                              .onClick((): void => {
                                this.deleteCustomAcpAgent(row.item.spec.id, row.control);
                              })
                          }
                          .width('100%')
                          .justifyContent(FlexAlign.End)
                          .alignItems(VerticalAlign.Center)
                        }
                        .width('100%')
                        .padding(OrbitTokens.SPACE_LG)
                        .alignItems(HorizontalAlign.Start)
                      } else {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Column({ space: 2 }) {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              Text(row.item.spec.name)
                                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .flexShrink(1)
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
                          .layoutWeight(1)

                          Button($r('app.string.settings_acp_test_btn'), { type: ButtonType.Capsule, stateEffect: true })
                            .attributeModifier(
                              orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                            )
                            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                            .flexShrink(0)
                            .enabled(this.testingAgentId.length === 0)
                            .accessibilityText($r('app.string.settings_acp_test_btn'))
                            .accessibilityDescription(row.item.spec.name)
                            .onClick((): void => {
                              this.testAcpAgent(row.item.spec.id, row.control);
                            })
                        }
                        .width('100%')
                        .padding(OrbitTokens.SPACE_LG)
                        .alignItems(VerticalAlign.Center)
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
            left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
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

@ComponentV2
export struct OrbitSettingsPermissionsGuardianPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guardianGuard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly rulesGuard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private guardian: GuardianPolicyConfigDto | null = null;
  @Local private loadingGuardian: boolean = false;
  @Local private savingGuardian: boolean = false;
  @Local private guardianError: string = '';
  @Local private rules: PermissionRuleRecordDto[] = [];
  @Local private loadingRules: boolean = false;
  @Local private rulesError: string = '';
  @Local private isRefreshing: boolean = false;
  @Local private showAddRule: boolean = false;
  @Local private ruleToolKind: string = 'shell';
  @Local private ruleDecision: string = 'allow';
  @Local private rulePattern: string = '';
  @Local private ruleFormError: string = '';
  @Local private savingRule: boolean = false;
  @Local private visibleEpoch: number = 1;
  @Local private guardianRiskItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.settings_risk_low') },
    { text: $r('app.string.settings_risk_medium') }
  ]);
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  private currentPermActionBinding(scopeKey: string): OrbitSettingsControlBinding {
    return createSettingsControlBinding(
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      this.visibleEpoch,
      scopeKey
    );
  }

  private isPermActionActive(binding: OrbitSettingsControlBinding): boolean {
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
  get boundRuleRows(): PermissionRuleRowBinding[] {
    const control = this.currentPermActionBinding('rules');
    const out: PermissionRuleRowBinding[] = [];
    for (let i = 0; i < this.rules.length; i++) {
      out.push({ rule: this.rules[i], control: control });
    }
    return out;
  }

  @Computed
  get guardianControlBindings(): OrbitSettingsControlBinding[] {
    return [this.currentPermActionBinding('guardian')];
  }
  @Computed
  get rulesPatternBindings(): OrbitSettingsControlBinding[] {
    return [this.currentPermActionBinding('rules_pattern')];
  }
  @Computed
  get rulesSaveBindings(): OrbitSettingsControlBinding[] {
    return [this.currentPermActionBinding('rules_save')];
  }
  @Computed
  get rulesAddToggleBindings(): OrbitSettingsControlBinding[] {
    return [this.currentPermActionBinding('rules_toggle_add')];
  }

  @Computed get guardianEnabled(): boolean {
    return this.guardian !== null && this.guardian.enabled;
  }
  @Computed get guardianRiskIndex(): number {
    return this.guardian !== null && this.guardian.auto_approve_max_risk === 'medium' ? 1 : 0;
  }
  @Computed get guardianAllowReadOnly(): boolean {
    return this.guardian !== null && this.guardian.allow_read_only_tools;
  }
  @Computed get guardianAllowWorkspaceTests(): boolean {
    return this.guardian !== null && this.guardian.allow_workspace_tests;
  }
  @Computed get guardianTier2Enabled(): boolean {
    return this.guardian !== null && this.guardian.llm_tier2_enabled;
  }

  @Computed
  get boundRuleToolKinds(): PermStringOptionBinding[] {
    const control = this.currentPermActionBinding('perm_rule_kind');
    const out: PermStringOptionBinding[] = [];
    for (let i = 0; i < RULE_TOOL_KINDS.length; i++) {
      out.push({ value: RULE_TOOL_KINDS[i], control: control });
    }
    return out;
  }

  @Computed
  get boundRuleDecisions(): PermStringOptionBinding[] {
    const control = this.currentPermActionBinding('perm_rule_decision');
    const out: PermStringOptionBinding[] = [];
    for (let i = 0; i < RULE_DECISIONS.length; i++) {
      out.push({ value: RULE_DECISIONS[i], control: control });
    }
    return out;
  }

  private ruleToolKindLabel(kind: string): Resource {
    if (kind === 'shell') {
      return $r('app.string.settings_rule_tool_shell');
    }
    if (kind === 'file_write') {
      return $r('app.string.settings_rule_tool_file_write');
    }
    if (kind === 'file_read') {
      return $r('app.string.settings_rule_tool_file_read');
    }
    if (kind === 'mcp_tool') {
      return $r('app.string.settings_rule_tool_mcp');
    }
    if (kind === 'network') {
      return $r('app.string.settings_rule_tool_network');
    }
    return $r('app.string.settings_rule_tool_any');
  }

  private rulePatternPlaceholder(): Resource {
    const patKind = defaultPatternKindForRuleTool(this.ruleToolKind);
    if (patKind === 'path_glob') {
      return $r('app.string.settings_rule_pattern_placeholder_path');
    }
    if (patKind === 'tool_name') {
      return $r('app.string.settings_rule_pattern_placeholder_tool');
    }
    return $r('app.string.settings_rule_pattern_placeholder');
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guardianGuard.setVisible(true);
    this.rulesGuard.setVisible(true);
    void this.loadAllData();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.guardianGuard.unmount();
    this.rulesGuard.unmount();
    this.pullRefreshCtrl.unmount();
    this.isRefreshing = false;
    this.loadingGuardian = false;
    this.loadingRules = false;
    this.savingGuardian = false;
    this.savingRule = false;
    this.showAddRule = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guardianGuard.invalidate(this.resolvedHostId(), 'guardian');
    this.rulesGuard.invalidate(this.resolvedHostId(), 'rules');
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.guardian = null;
    this.savingGuardian = false;
    this.guardianError = '';
    this.rules = [];
    this.savingRule = false;
    this.showAddRule = false;
    this.rulesError = '';
    this.ruleFormError = '';
    if (this.pageMounted && this.pageVisible) {
      void this.loadAllData();
    }
  }

  private async loadAllData(): Promise<void> {
    await Promise.all<void>([this.loadGuardian(), this.loadRules()]);
  }

  private handlePullRefresh(): void {
    const scope = `${this.resolvedHostId()}::permissions_guardian::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.loadAllData();
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private async loadGuardian(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loadingGuardian = false;
      return;
    }
    const target = this.resolvedHostId();
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guardianGuard.beginLoad(target, 'guardian', this.store.hostSelectionEpoch, this.rootEpoch);
    if (target.length === 0) {
      this.loadingGuardian = false;
      return;
    }
    this.loadingGuardian = true;
    this.guardianError = '';
    try {
      const res = await this.store.getGuardianConfigScoped(target);
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        capturedVisibleEpoch !== this.visibleEpoch ||
        !this.guardianGuard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.loadingGuardian = false;
      if (res.ok && res.data !== null) {
        this.guardian = res.data;
      } else {
        this.guardianError = res.errorDetail;
      }
    } catch (_err) {
      if (
        this.pageMounted &&
        this.pageVisible &&
        capturedVisibleEpoch === this.visibleEpoch &&
        this.guardianGuard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.loadingGuardian = false;
      }
    }
  }

  private saveGuardian(next: GuardianPolicyConfigDto, binding: OrbitSettingsControlBinding): void {
    if (!this.isPermActionActive(binding) || binding.hostId.length === 0 || this.savingGuardian) {
      return;
    }
    const token = this.guardianGuard.beginItemWrite(
      binding.hostId,
      'guardian',
      'policy',
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.savingGuardian = true;
    this.guardianError = '';
    this.store.updateGuardianConfigScoped(binding.hostId, next).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guardianGuard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.savingGuardian = false;
      if (res.ok && res.data !== null) {
        const nextPolicy = res.data;
        const toggleDisclosure = this.guardian === null || this.guardian.enabled !== nextPolicy.enabled;
        if (toggleDisclosure) {
          OrbitTheme.animateDisclosure(
            this.getUIContext(),
            this.store.reducedMotion,
            (): void => {
              this.guardian = nextPolicy;
            }
          );
        } else {
          this.guardian = nextPolicy;
        }
        this.store.triggerHapticPreset('success');
      } else {
        this.guardianError = res.errorDetail;
        this.store.triggerHapticPreset('warning');
      }
    }).catch((_err: Object): void => {
      if (
        this.pageMounted &&
        this.guardianGuard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.savingGuardian = false;
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private cloneGuardianWith(
    field: string,
    boolVal: boolean,
    riskVal: string = ''
  ): GuardianPolicyConfigDto | null {
    const cur = this.guardian;
    if (cur === null) {
      return null;
    }
    return {
      enabled: field === 'enabled' ? boolVal : cur.enabled,
      auto_approve_max_risk: field === 'risk' && riskVal.length > 0 ? riskVal : cur.auto_approve_max_risk,
      use_ai_classifier_for_medium: field === 'ai_medium' ? boolVal : cur.use_ai_classifier_for_medium,
      classifier_timeout_ms: cur.classifier_timeout_ms,
      allow_read_only_tools: field === 'read_only' ? boolVal : cur.allow_read_only_tools,
      allow_workspace_tests: field === 'tests' ? boolVal : cur.allow_workspace_tests,
      blocked_command_patterns: cur.blocked_command_patterns,
      trusted_command_prefixes: cur.trusted_command_prefixes,
      llm_tier2_enabled: field === 'tier2' ? boolVal : cur.llm_tier2_enabled,
      llm_provider: cur.llm_provider,
      llm_model: cur.llm_model,
      llm_timeout_ms: cur.llm_timeout_ms
    };
  }

  private async loadRules(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loadingRules = false;
      return;
    }
    const target = this.resolvedHostId();
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.rulesGuard.beginLoad(target, 'rules', this.store.hostSelectionEpoch, this.rootEpoch);
    if (target.length === 0) {
      this.loadingRules = false;
      return;
    }
    this.loadingRules = true;
    this.rulesError = '';
    try {
      const res = await this.store.listPermissionRulesScoped(target, null);
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        capturedVisibleEpoch !== this.visibleEpoch ||
        !this.rulesGuard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.loadingRules = false;
      if (res.ok && res.data !== null) {
        this.rules = res.data;
      } else {
        this.rulesError = res.errorDetail;
      }
    } catch (_err) {
      if (
        this.pageMounted &&
        this.pageVisible &&
        capturedVisibleEpoch === this.visibleEpoch &&
        this.rulesGuard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.loadingRules = false;
      }
    }
  }

  private saveNewRule(binding: OrbitSettingsControlBinding): void {
    if (!this.isPermActionActive(binding)) {
      return;
    }
    const target = binding.hostId;
    const pat = this.rulePattern.trim();
    if (target.length === 0 || pat.length === 0 || this.savingRule) {
      return;
    }
    const input: UpsertPermissionRuleInputDto = {
      scope_kind: 'host',
      tool_kind: this.ruleToolKind,
      pattern_kind: defaultPatternKindForRuleTool(this.ruleToolKind),
      pattern: pat,
      decision: this.ruleDecision,
      source: 'manual'
    };
    const token = this.rulesGuard.beginItemWrite(
      target,
      'rules',
      'create',
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.savingRule = true;
    this.ruleFormError = '';
    this.store.upsertPermissionRuleScoped(target, input).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.rulesGuard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.savingRule = false;
      if (res.ok && res.data !== null) {
        this.rulePattern = '';
        this.ruleFormError = '';
        this.showAddRule = false;
        this.store.showToastResource($r('app.string.settings_rule_saved_toast'), false);
        this.store.triggerHapticPreset('success');
        void this.loadRules();
      } else {
        this.ruleFormError = res.errorDetail;
        this.store.triggerHapticPreset('warning');
      }
    }).catch((_err: Object): void => {
      if (
        this.pageMounted &&
        this.rulesGuard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.savingRule = false;
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private confirmDeleteRule(row: PermissionRuleRowBinding): void {
    if (!this.isPermActionActive(row.control) || row.control.hostId.length === 0) {
      return;
    }
    const rule = row.rule;
    const snap = this.rulesGuard.freezeDeleteConfirm(
      row.control.hostId,
      'rules',
      '',
      rule.id,
      row.control.hostSelectionEpoch,
      row.control.rootEpoch
    );
    this.getUIContext().showAlertDialog({
      title: $r('app.string.settings_rule_delete_title'),
      message: $r('app.string.settings_rule_delete_message', rule.pattern),
      autoCancel: true,
      cancel: () => {
        this.rulesGuard.cancelDeleteConfirm();
      },
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {
          this.rulesGuard.cancelDeleteConfirm();
        }
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          if (
            !this.isPermActionActive(row.control) ||
            !this.rulesGuard.isDeleteConfirmValid(
              snap,
              this.resolvedHostId(),
              'rules',
              '',
              this.store.hostSelectionEpoch,
              this.rootEpoch
            )
          ) {
            return;
          }
          const writeToken = this.rulesGuard.beginItemWrite(
            snap.hostId,
            'rules',
            snap.itemId,
            snap.globalHostEpoch,
            snap.rootEpoch
          );
          this.store.deletePermissionRuleScoped(snap.hostId, snap.itemId).then((res) => {
            if (
              !this.pageMounted ||
              !this.pageVisible ||
              row.control.visibleEpoch !== this.visibleEpoch ||
              !this.rulesGuard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)
            ) {
              return;
            }
            if (res.ok) {
              this.store.showToastResource($r('app.string.settings_rule_deleted_toast'), false);
              this.store.triggerHapticPreset('warning');
              this.rules = this.rules.filter((r: PermissionRuleRecordDto): boolean => r.id !== snap.itemId);
            } else {
              this.rulesError = res.errorDetail;
              this.store.triggerHapticPreset('warning');
            }
          }).catch((_err: Object): void => {
            if (
              this.pageMounted &&
              this.pageVisible &&
              this.rulesGuard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)
            ) {
              this.store.triggerHapticPreset('warning');
            }
          });
        }
      }
    });
  }

  @Builder
  private renderCreateRuleButton() {
    ForEach(
      this.rulesAddToggleBindings,
      (ctrl: OrbitSettingsControlBinding): void => {
        Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
          )
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
          .accessibilityText($r('app.string.settings_rule_add_title'))
          .onClick((): void => {
            if (!this.isPermActionActive(ctrl)) {
              return;
            }
            this.ruleFormError = '';
            this.showAddRule = true;
            this.store.triggerHapticPreset('selection');
          })
      },
      (ctrl: OrbitSettingsControlBinding): string => `rules_add_t_${ctrl.renderKey}`
    )
  }

  @Builder
  private renderAddRuleSheet() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.settings_rule_add_title'),
        onClose: (): void => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.showAddRule = false;
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.ruleFormError.length > 0) {
            Text(this.ruleFormError)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_MD)
          }

          // 1. Decision (Allow / Deny)
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_decision_label'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            Row({ space: OrbitTokens.SPACE_XS }) {
              ForEach(
                this.boundRuleDecisions,
                (row: PermStringOptionBinding): void => {
                  Button(
                    row.value === 'allow'
                      ? $r('app.string.settings_rule_decision_allow')
                      : $r('app.string.settings_rule_decision_deny'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonMeta(
                        this.ruleDecision === row.value
                          ? ORBIT_COLOR.onAccent
                          : ORBIT_COLOR.fgSecondary,
                        this.ruleDecision === row.value
                          ? ORBIT_COLOR.accentPrimaryFill
                          : ORBIT_COLOR.listCard
                      )
                    )
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .layoutWeight(1)
                    .accessibilitySelected(this.ruleDecision === row.value)
                    .accessibilityDescription($r('app.string.settings_rule_decision_label'))
                    .onClick((): void => {
                      if (!this.isPermActionActive(row.control)) {
                        return;
                      }
                      this.ruleDecision = row.value;
                      this.store.triggerHapticPreset('selection');
                    })
                },
                (row: PermStringOptionBinding): string => `rdec_${row.control.renderKey}_${row.value}`
              )
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 2. Tool Kind (localized)
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_tool_label'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            Scroll() {
              Row({ space: OrbitTokens.SPACE_XS }) {
                ForEach(
                  this.boundRuleToolKinds,
                  (row: PermStringOptionBinding): void => {
                    Button(this.ruleToolKindLabel(row.value), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(
                          this.ruleToolKind === row.value
                            ? ORBIT_COLOR.onAccent
                            : ORBIT_COLOR.fgSecondary,
                          this.ruleToolKind === row.value
                            ? ORBIT_COLOR.accentPrimaryFill
                            : ORBIT_COLOR.listCard
                        )
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                      .accessibilitySelected(this.ruleToolKind === row.value)
                      .accessibilityDescription($r('app.string.settings_rule_tool_label'))
                      .onClick((): void => {
                        if (!this.isPermActionActive(row.control)) {
                          return;
                        }
                        this.ruleToolKind = row.value;
                        this.store.triggerHapticPreset('selection');
                      })
                  },
                  (row: PermStringOptionBinding): string => `rtk_${row.control.renderKey}_${row.value}`
                )
              }
            }
            .align(Alignment.Start)
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 3. Pattern input (stable key keeps IME focus when switching tool kind)
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_pattern_label'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            ForEach(
              this.rulesPatternBindings,
              (ctrl: OrbitSettingsControlBinding): void => {
                TextInput({
                  placeholder: this.rulePatternPlaceholder(),
                  text: this.rulePattern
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
                  .accessibilityText($r('app.string.settings_rule_pattern_input_a11y'))
                  .onChange((v: string): void => {
                    if (!this.isPermActionActive(ctrl)) {
                      return;
                    }
                    this.rulePattern = v;
                  })
              },
              (ctrl: OrbitSettingsControlBinding): string => `rules_pat_${ctrl.renderKey}`
            )
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          ForEach(
            this.rulesSaveBindings,
            (ctrl: OrbitSettingsControlBinding): void => {
              Button($r('app.string.action_save'), { type: ButtonType.Normal, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                )
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .enabled(!this.savingRule && this.rulePattern.trim().length > 0)
                .opacity(!this.savingRule && this.rulePattern.trim().length > 0 ? 1.0 : 0.45)
                .accessibilityText($r('app.string.action_save'))
                .onClick((): void => {
                  if (!this.isPermActionActive(ctrl)) {
                    return;
                  }
                  dismissHarmonyKeyboard(this.getUIContext());
                  this.saveNewRule(ctrl);
                })
            },
            (ctrl: OrbitSettingsControlBinding): string => `rules_save_${ctrl.renderKey}`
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
            // Guardian Policy (Default Permission Mode lives exclusively in General settings)
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_guardian_section'), isFirst: true })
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
              if (this.loadingGuardian && this.guardian === null) {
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

              if (this.guardianError.length > 0) {
                ListItem() {
                  Text(this.guardianError)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .width('100%')
                    .padding(OrbitTokens.SPACE_MD)
                    .backgroundColor(ORBIT_COLOR.listCard)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                }
              }

              if (this.guardian !== null) {
                ForEach(
                  this.guardianControlBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    ListItemGroup() {
                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text($r('app.string.settings_guardian_enable'))
                            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .layoutWeight(1)
                          Toggle({ type: ToggleType.Switch, isOn: this.guardianEnabled })
                            .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                            .switchPointColor(orbitSwitchPointColor(this.guardianEnabled))
                            .enabled(!this.savingGuardian)
                            .accessibilityText($r('app.string.settings_guardian_enable'))
                            .onChange((val: boolean): void => {
                              if (val !== this.guardianEnabled) {
                                const next = this.cloneGuardianWith('enabled', val);
                                if (next !== null) {
                                  this.saveGuardian(next, ctrl);
                                }
                              }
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
                      }

                      if (this.guardianEnabled) {
                        ListItem() {
                          Column({ space: OrbitTokens.SPACE_SM }) {
                            Text($r('app.string.settings_guardian_max_risk'))
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .width('100%')
                            CapsuleSegmentButtonV2({
                              items: this.guardianRiskItems,
                              selectedIndex: this.guardianRiskIndex,
                              onItemClicked: (idx: number): void => {
                                if (this.savingGuardian || idx < 0 || idx >= GUARDIAN_RISK_LEVELS.length) {
                                  return;
                                }
                                const lvl = GUARDIAN_RISK_LEVELS[idx];
                                if (this.guardian !== null && this.guardian.auto_approve_max_risk !== lvl) {
                                  const next = this.cloneGuardianWith('risk', false, lvl);
                                  if (next !== null) {
                                    this.saveGuardian(next, ctrl);
                                  }
                                }
                              },
                              itemFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                              itemSelectedFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                              itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                              itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                              itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                              itemMinHeight: LengthMetrics.vp(OrbitTokens.HIT_COMPACT)
                            })
                              .width('100%')
                              .enabled(!this.savingGuardian)
                              .opacity(this.savingGuardian ? 0.5 : 1)
                          }
                          .width('100%')
                          .padding({
                            left: OrbitTokens.SPACE_LG,
                            right: OrbitTokens.SPACE_LG,
                            top: OrbitTokens.SPACE_MD,
                            bottom: OrbitTokens.SPACE_MD
                          })
                          .alignItems(HorizontalAlign.Start)
                        }
                        .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))

                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Text($r('app.string.settings_guardian_read_only'))
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .layoutWeight(1)
                            Toggle({ type: ToggleType.Switch, isOn: this.guardianAllowReadOnly })
                              .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                              .switchPointColor(orbitSwitchPointColor(this.guardianAllowReadOnly))
                              .enabled(!this.savingGuardian)
                              .accessibilityText($r('app.string.settings_guardian_read_only'))
                              .onChange((val: boolean): void => {
                                if (val !== this.guardianAllowReadOnly) {
                                  const next = this.cloneGuardianWith('read_only', val);
                                  if (next !== null) {
                                    this.saveGuardian(next, ctrl);
                                  }
                                }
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
                        }
                        .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))

                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Text($r('app.string.settings_guardian_workspace_tests'))
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .layoutWeight(1)
                            Toggle({ type: ToggleType.Switch, isOn: this.guardianAllowWorkspaceTests })
                              .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                              .switchPointColor(orbitSwitchPointColor(this.guardianAllowWorkspaceTests))
                              .enabled(!this.savingGuardian)
                              .accessibilityText($r('app.string.settings_guardian_workspace_tests'))
                              .onChange((val: boolean): void => {
                                if (val !== this.guardianAllowWorkspaceTests) {
                                  const next = this.cloneGuardianWith('tests', val);
                                  if (next !== null) {
                                    this.saveGuardian(next, ctrl);
                                  }
                                }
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
                        }
                        .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))

                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Text($r('app.string.settings_guardian_tier2'))
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .layoutWeight(1)
                            Toggle({ type: ToggleType.Switch, isOn: this.guardianTier2Enabled })
                              .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                              .switchPointColor(orbitSwitchPointColor(this.guardianTier2Enabled))
                              .enabled(!this.savingGuardian)
                              .accessibilityText($r('app.string.settings_guardian_tier2'))
                              .onChange((val: boolean): void => {
                                if (val !== this.guardianTier2Enabled) {
                                  const next = this.cloneGuardianWith('tier2', val);
                                  if (next !== null) {
                                    this.saveGuardian(next, ctrl);
                                  }
                                }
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
                        }
                        .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))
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
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `guard_${ctrl.renderKey}`
                )
              }

              // Saved Permission Rules (create via bindSheet modal)
              ListItem() {
                OrbitSectionHeader({
                  title: $r('app.string.settings_rules_section'),
                  trailing: (): void => {
                    this.renderCreateRuleButton();
                  }
                })
              }

              if (this.rulesError.length > 0) {
                ListItem() {
                  Text(this.rulesError)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .width('100%')
                    .padding(OrbitTokens.SPACE_MD)
                    .backgroundColor(ORBIT_COLOR.listCard)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                }
              }

              if (this.rules.length === 0 && !this.loadingRules) {
                ListItem() {
                  Text($r('app.string.settings_rules_empty'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .width('100%')
                    .padding(OrbitTokens.SPACE_LG)
                    .backgroundColor(ORBIT_COLOR.listCard)
                    .borderRadius(OrbitTokens.RADIUS_LG)
                }
              } else if (this.boundRuleRows.length > 0) {
                ListItemGroup() {
                  ForEach(
                    this.boundRuleRows,
                    (row: PermissionRuleRowBinding): void => {
                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Column({ space: 2 }) {
                            Text(row.rule.pattern)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(2)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .width('100%')
                            Text() {
                              Span(
                                row.rule.decision === 'allow'
                                  ? $r('app.string.settings_rule_decision_allow')
                                  : $r('app.string.settings_rule_decision_deny')
                              )
                                .font(orbitSpanMetaFont(FontWeight.Medium))
                                .fontColor(
                                  row.rule.decision === 'deny'
                                    ? ORBIT_COLOR.statusDanger
                                    : ORBIT_COLOR.statusDirect
                                )
                              Span(' · ')
                                .font(orbitSpanMetaFont())
                                .fontColor(ORBIT_COLOR.fgMuted)
                              Span(this.ruleToolKindLabel(row.rule.tool_kind))
                                .font(orbitSpanMetaFont())
                                .fontColor(ORBIT_COLOR.fgMuted)
                              Span(' · ')
                                .font(orbitSpanMetaFont())
                                .fontColor(ORBIT_COLOR.fgMuted)
                              Span(
                                row.rule.scope_kind === 'project'
                                  ? $r('app.string.settings_rule_scope_project')
                                  : $r('app.string.settings_rule_scope_host')
                              )
                                .font(orbitSpanMetaFont())
                                .fontColor(ORBIT_COLOR.fgMuted)
                            }
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(2)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .width('100%')
                          }
                          .alignItems(HorizontalAlign.Start)
                          .layoutWeight(1)

                          Button($r('app.string.action_delete'), { type: ButtonType.Capsule, stateEffect: true })
                            .attributeModifier(
                              orbitButtonMeta(ORBIT_COLOR.statusDanger, ORBIT_COLOR.subtleSurface)
                            )
                            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                            .flexShrink(0)
                            .accessibilityText($r('app.string.action_delete'))
                            .accessibilityDescription(row.rule.pattern)
                            .onClick((): void => {
                              this.confirmDeleteRule(row);
                            })
                        }
                        .width('100%')
                        .padding(OrbitTokens.SPACE_LG)
                        .alignItems(VerticalAlign.Center)
                      }
                    },
                    (row: PermissionRuleRowBinding): string => `prule_${row.control.renderKey}_${row.rule.id}`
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
          }
          .width('100%')
          .height('100%')
          .padding({
            left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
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
      .bindSheet($$this.showAddRule, this.renderAddRuleSheet(), {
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
    .title($r('app.string.settings_item_permissions_guardian'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown(() => {
      const wasHidden =
        this.hasHiddenSinceAppear || !this.pageVisible || !this.guardianGuard.isVisible || !this.rulesGuard.isVisible;
      this.hasHiddenSinceAppear = false;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.guardianGuard.setVisible(true);
        this.rulesGuard.setVisible(true);
        void this.loadAllData();
      }
    })
    .onHidden(() => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.guardianGuard.setVisible(false);
      this.rulesGuard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.loadingGuardian = false;
      this.loadingRules = false;
      this.savingGuardian = false;
      this.savingRule = false;
      this.showAddRule = false;
    })
  }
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
