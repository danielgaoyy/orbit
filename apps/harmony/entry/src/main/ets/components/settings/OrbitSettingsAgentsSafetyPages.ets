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
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitDisclosureChevron,
  OrbitIcon,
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

interface GuardianPolicyBinding {
  policy: GuardianPolicyConfigDto;
  control: OrbitSettingsControlBinding;
}

interface PermStringOptionBinding {
  value: string;
  control: OrbitSettingsControlBinding;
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

  private resolveTargetDefaultModelLabel(): string {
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
      'acp_refresh',
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
    this.loadingRegistry = true;
    if (showErrors) {
      this.errorText = '';
    }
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
    });
  }

  @Builder
  private renderAddCustomAcpSheet() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.settings_acp_add_custom'),
        onClose: () => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.showAddCustomAcp = false;
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.customFormError.length > 0) {
            Text(this.customFormError)
              .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_MD)
          }

          ForEach(
            [this.currentAgentsActionBinding('acp_inputs')],
            (ctrl: OrbitSettingsControlBinding) => {
              Column({ space: OrbitTokens.SPACE_SM }) {
                TextInput({
                  placeholder: $r('app.string.settings_acp_id_placeholder'),
                  text: this.customAcpId
                })
                  .attributeModifier(
                    orbitInputMono(
                      this.store.palette.fgPrimary,
                      this.store.palette.fgMuted,
                      this.store.palette.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_acp_id_input_a11y'))
                  .onChange((v: string) => {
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
                      this.store.palette.fgPrimary,
                      this.store.palette.fgMuted,
                      this.store.palette.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_acp_name_input_a11y'))
                  .onChange((v: string) => {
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
                      this.store.palette.fgPrimary,
                      this.store.palette.fgMuted,
                      this.store.palette.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_acp_cmd_input_a11y'))
                  .onChange((v: string) => {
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
                      this.store.palette.fgPrimary,
                      this.store.palette.fgMuted,
                      this.store.palette.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_acp_args_input_a11y'))
                  .onChange((v: string) => {
                    if (!this.isAgentsActionActive(ctrl)) {
                      return;
                    }
                    this.customAcpArgs = v;
                  })
              }
              .width('100%')
            },
            (ctrl: OrbitSettingsControlBinding) => `acp_in_${ctrl.renderKey}`
          )

          ForEach(
            [this.currentAgentsActionBinding('acp_save')],
            (ctrl: OrbitSettingsControlBinding) => {
              Button($r('app.string.action_save'), { type: ButtonType.Normal, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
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
                .onClick(() => {
                  if (!this.isAgentsActionActive(ctrl)) {
                    return;
                  }
                  dismissHarmonyKeyboard(this.getUIContext());
                  this.saveCustomAcpAgent(ctrl);
                })
            },
            (ctrl: OrbitSettingsControlBinding) => `acp_save_${ctrl.renderKey}`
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
    .backgroundColor(this.store.palette.groupedCanvas)
  }

  build() {
    NavDestination() {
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
                  [this.currentAgentsActionBinding('agent_expand_provider')],
                  (ctrl: OrbitSettingsControlBinding) => {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Text($r('app.string.settings_agents_provider_label'))
                          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        Blank()
                        OrbitProviderBrandIcon({ provider: this.targetDefaultProvider, iconSize: 15 })
                        Text(formatProviderLabel(this.targetDefaultProvider))
                          .attributeModifier(orbitTextMono(this.store.palette.accentPrimary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .constraintSize({ maxWidth: '50%' })
                        OrbitDisclosureChevron({
                          expanded: this.expandedPicker === 'provider',
                          iconSize: 12,
                          slotSize: 16,
                          iconColor: this.store.palette.fgMuted
                        })
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                    .backgroundColor(Color.Transparent)
                    .accessibilityText($r('app.string.settings_agents_select_provider_hint'))
                    .onClick(() => {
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
                  (ctrl: OrbitSettingsControlBinding) => `ag_exp_p_${ctrl.renderKey}`
                )

                if (this.expandedPicker === 'provider') {
                  Column({ space: OrbitTokens.SPACE_XS }) {
                    if (this.boundSelectableProviders.length === 0) {
                      Text($r('app.string.settings_agents_no_providers'))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, bottom: OrbitTokens.SPACE_SM })
                    } else {
                      ForEach(
                        this.boundSelectableProviders,
                        (row: AgentsProviderCatalogBinding) => {
                          Button({ type: ButtonType.Normal, stateEffect: true }) {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              OrbitProviderBrandIcon({ provider: row.catalog.provider, iconSize: 16 })
                              Text(formatProviderLabel(row.catalog.provider))
                                .attributeModifier(
                                  orbitTextMeta(
                                    this.targetDefaultProvider === row.catalog.provider
                                      ? this.store.palette.accentPrimary
                                      : this.store.palette.fgPrimary,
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
                                OrbitIcon({
                                  icon: $r('app.media.ic_lucide_check'),
                                  iconSize: 13,
                                  iconColor: this.store.palette.accentPrimary
                                })
                              }
                            }
                            .width('100%')
                            .alignItems(VerticalAlign.Center)
                          }
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                          .backgroundColor(
                            this.targetDefaultProvider === row.catalog.provider
                              ? this.store.palette.subtleSurface
                              : Color.Transparent
                          )
                          .borderRadius(OrbitTokens.RADIUS_SM)
                          .accessibilityText(formatProviderLabel(row.catalog.provider))
                          .onClick(() => {
                            if (!this.isAgentsActionActive(row.control)) {
                              return;
                            }
                            this.selectDefaultProvider(row.control.hostId, row.catalog.provider);
                          })
                        },
                        (row: AgentsProviderCatalogBinding) => `popt_${row.control.renderKey}_${row.catalog.provider}`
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
                  [this.currentAgentsActionBinding('agent_expand_model')],
                  (ctrl: OrbitSettingsControlBinding) => {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Text($r('app.string.settings_agents_model_label'))
                          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        Blank()
                        Text(
                          this.targetDefaultModel.length > 0
                            ? this.resolveTargetDefaultModelLabel()
                            : $r('app.string.common_default')
                        )
                          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .constraintSize({ maxWidth: '58%' })
                        OrbitDisclosureChevron({
                          expanded: this.expandedPicker === 'model',
                          iconSize: 12,
                          slotSize: 16,
                          iconColor: this.store.palette.fgMuted
                        })
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                    .backgroundColor(Color.Transparent)
                    .accessibilityText($r('app.string.settings_agents_select_model_hint'))
                    .onClick(() => {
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
                  (ctrl: OrbitSettingsControlBinding) => `ag_exp_m_${ctrl.renderKey}`
                )

                if (this.expandedPicker === 'model') {
                  Column({ space: OrbitTokens.SPACE_XS }) {
                    if (this.activeProviderModels.length === 0) {
                      Text($r('app.string.settings_agents_no_models'))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, bottom: OrbitTokens.SPACE_SM })
                    } else {
                      ForEach(
                        this.boundProviderModels,
                        (row: AgentsModelOptionBinding) => {
                          Button({ type: ButtonType.Normal, stateEffect: true }) {
                            Row({ space: OrbitTokens.SPACE_SM }) {
                              Text(row.spec.label || row.spec.id)
                                .attributeModifier(
                                  orbitTextMeta(
                                    this.targetDefaultModel === row.spec.id
                                      ? this.store.palette.accentPrimary
                                      : this.store.palette.fgPrimary,
                                    this.targetDefaultModel === row.spec.id ? FontWeight.Medium : FontWeight.Regular
                                  )
                                )
                                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .layoutWeight(1)
                              if (this.targetDefaultModel === row.spec.id) {
                                OrbitIcon({
                                  icon: $r('app.media.ic_lucide_check'),
                                  iconSize: 13,
                                  iconColor: this.store.palette.accentPrimary
                                })
                              }
                            }
                            .width('100%')
                            .alignItems(VerticalAlign.Center)
                          }
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                          .backgroundColor(
                            this.targetDefaultModel === row.spec.id
                              ? this.store.palette.subtleSurface
                              : Color.Transparent
                          )
                          .borderRadius(OrbitTokens.RADIUS_SM)
                          .accessibilityText(row.spec.label || row.spec.id)
                          .onClick(() => {
                            if (!this.isAgentsActionActive(row.control)) {
                              return;
                            }
                            this.store.setHostDefaultModel(row.control.hostId, row.spec.id);
                          })
                        },
                        (row: AgentsModelOptionBinding) => `mopt_${row.control.renderKey}_${row.spec.id}`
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
                  [this.currentAgentsActionBinding('agent_expand_effort')],
                  (ctrl: OrbitSettingsControlBinding) => {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Text($r('app.string.settings_agents_effort_label'))
                          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        Blank()
                        Text(
                          this.targetDefaultEffort.length > 0
                            ? formatEffortLabel(this.targetDefaultEffort)
                            : $r('app.string.common_default')
                        )
                          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        OrbitDisclosureChevron({
                          expanded: this.expandedPicker === 'effort',
                          iconSize: 12,
                          slotSize: 16,
                          iconColor: this.store.palette.fgMuted
                        })
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                    .backgroundColor(Color.Transparent)
                    .accessibilityText($r('app.string.settings_agents_select_effort_hint'))
                    .onClick(() => {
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
                  (ctrl: OrbitSettingsControlBinding) => `ag_exp_e_${ctrl.renderKey}`
                )

                if (this.expandedPicker === 'effort') {
                  Scroll() {
                    Row({ space: OrbitTokens.SPACE_XS }) {
                      ForEach(
                        this.boundEfforts,
                        (row: AgentsEffortOptionBinding) => {
                          Button(formatEffortLabel(row.effort), { type: ButtonType.Capsule, stateEffect: true })
                            .attributeModifier(
                              orbitButtonMeta(
                                this.targetDefaultEffort === row.effort
                                  ? this.store.palette.onAccent
                                  : this.store.palette.fgSecondary,
                                this.targetDefaultEffort === row.effort
                                  ? this.store.palette.accentPrimaryFill
                                  : this.store.palette.subtleSurface
                              )
                            )
                            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                            .accessibilityText(formatEffortLabel(row.effort))
                            .onClick(() => {
                              if (!this.isAgentsActionActive(row.control)) {
                                return;
                              }
                              this.store.setHostDefaultEffort(row.control.hostId, row.effort);
                            })
                        },
                        (row: AgentsEffortOptionBinding) => `eff_${row.control.renderKey}_${row.effort}`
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
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .clip(true)
          .divider({
            strokeWidth: OrbitTokens.HAIRLINE,
            color: this.store.palette.hairline,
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
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            ListItemGroup() {
              ForEach(
                this.boundProviderCatalogs,
                (row: AgentsProviderCatalogBinding) => {
                  ListItem() {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        OrbitProviderBrandIcon({ provider: row.catalog.provider, iconSize: 18 })
                        Column({ space: 2 }) {
                          Text(formatProviderLabel(row.catalog.provider))
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          Text($r('app.string.settings_agents_model_count', row.catalog.models.length))
                            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        .alignItems(HorizontalAlign.Start)
                        .layoutWeight(1)

                        if (this.targetDefaultProvider === row.catalog.provider) {
                          OrbitIcon({
                            icon: $r('app.media.ic_lucide_check'),
                            iconSize: 15,
                            iconColor: this.store.palette.accentPrimary
                          })
                        }
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .backgroundColor(Color.Transparent)
                    .accessibilityText(formatProviderLabel(row.catalog.provider))
                    .onClick(() => {
                      if (!this.isAgentsActionActive(row.control)) {
                        return;
                      }
                      this.selectDefaultProvider(row.control.hostId, row.catalog.provider);
                    })
                  }
                },
                (row: AgentsProviderCatalogBinding) => `prov_${row.control.renderKey}_${row.catalog.provider}`
              )

              if (this.hasHiddenUninstalledProviders) {
                ForEach(
                  [this.currentAgentsActionBinding('prov_toggle_all')],
                  (ctrl: OrbitSettingsControlBinding) => {
                    ListItem() {
                      Button(
                        this.showAllProviders
                          ? $r('app.string.common_hide')
                          : $r('app.string.settings_agents_show_all_providers'),
                        { type: ButtonType.Normal, stateEffect: true }
                      )
                        .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, Color.Transparent))
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .accessibilityText(
                          this.showAllProviders
                            ? $r('app.string.common_hide')
                            : $r('app.string.settings_agents_show_all_providers')
                        )
                        .onClick(() => {
                          if (!this.isAgentsActionActive(ctrl)) {
                            return;
                          }
                          this.showAllProviders = !this.showAllProviders;
                          this.store.triggerHapticPreset('selection');
                        })
                    }
                  },
                  (ctrl: OrbitSettingsControlBinding) => `prov_all_${ctrl.renderKey}_${this.showAllProviders ? '1' : '0'}`
                )
              }
            }
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .clip(true)
            .divider({
              strokeWidth: OrbitTokens.HAIRLINE,
              color: this.store.palette.hairline,
              startMargin: OrbitTokens.SPACE_LG,
              endMargin: OrbitTokens.SPACE_LG
            })
          }

          // ACP Registry (refresh via pull-to-refresh; create via bindSheet; test result via Toast)
          ListItem() {
            Row({ space: OrbitTokens.SPACE_XS }) {
              Column() {
                OrbitSectionHeader({ title: $r('app.string.settings_acp_registry_section') })
              }
              .layoutWeight(1)
              ForEach(
                [this.currentAgentsActionBinding('acp_toggle_add')],
                (ctrl: OrbitSettingsControlBinding) => {
                  Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(
                      orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
                    )
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                    .enabled(ctrl.hostId.length > 0)
                    .accessibilityText($r('app.string.settings_acp_add_custom'))
                    .onClick(() => {
                      if (!this.isAgentsActionActive(ctrl)) {
                        return;
                      }
                      this.customFormError = '';
                      this.showAddCustomAcp = true;
                      this.store.triggerHaptic('selection');
                    })
                },
                (ctrl: OrbitSettingsControlBinding) => `acp_add_t_${ctrl.renderKey}`
              )
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }

          if (this.errorText.length > 0) {
            ListItem() {
              Text(this.errorText)
                .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .width('100%')
                .padding(OrbitTokens.SPACE_MD)
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_MD)
            }
          }

          if (this.loadingRegistry && this.acpAgents.length === 0) {
            ListItem() {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                Text($r('app.string.common_loading'))
                  .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.acpAgents.length === 0) {
            ListItem() {
              Text($r('app.string.settings_acp_empty'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            ListItemGroup() {
              ForEach(
                this.boundAcpAgents,
                (row: AgentsAcpRowBinding) => {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Column({ space: 3 }) {
                        Row({ space: 6 }) {
                          Text(row.item.spec.name)
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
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
                                row.item.installed ? this.store.palette.statusDirect : this.store.palette.fgMuted
                              )
                            )
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        Text(`${row.item.spec.command}${row.item.spec.args.length > 0 ? ' ' + row.item.spec.args.join(' ') : ''}`)
                          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)

                      Button($r('app.string.settings_acp_test_btn'), { type: ButtonType.Capsule, stateEffect: true })
                        .attributeModifier(
                          orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.subtleSurface)
                        )
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .padding({ left: 10, right: 10 })
                        .enabled(this.testingAgentId.length === 0)
                        .accessibilityText($r('app.string.settings_acp_test_btn'))
                        .onClick(() => {
                          this.testAcpAgent(row.item.spec.id, row.control);
                        })

                      if (row.item.spec.source === 'custom') {
                        Button($r('app.string.action_delete'), { type: ButtonType.Capsule, stateEffect: true })
                          .attributeModifier(
                            orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.subtleSurface)
                          )
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                          .padding({ left: 10, right: 10 })
                          .accessibilityText($r('app.string.action_delete'))
                          .onClick(() => {
                            this.deleteCustomAcpAgent(row.item.spec.id, row.control);
                          })
                      }
                    }
                    .width('100%')
                    .padding(OrbitTokens.SPACE_LG)
                    .alignItems(VerticalAlign.Center)
                  }
                },
                (row: AgentsAcpRowBinding) => `acp_${row.control.renderKey}_${row.item.spec.id}`
              )
            }
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .clip(true)
            .divider({
              strokeWidth: OrbitTokens.HAIRLINE,
              color: this.store.palette.hairline,
              startMargin: OrbitTokens.SPACE_LG,
              endMargin: OrbitTokens.SPACE_LG
            })
          }
        }
        .width('100%')
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
      }
      .pullToRefresh(true)
      .onRefreshing(() => {
        this.handlePullRefresh();
      })
      .width('100%')
      .height('100%')
      .bindSheet($$this.showAddCustomAcp, this.renderAddCustomAcpSheet(), {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        dragBar: true,
        showClose: false,
        radius: { topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 },
        keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
        backgroundColor: this.store.palette.groupedCanvas,
        onWillDismiss: (action: DismissSheetAction) => {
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
    .backButtonIcon($r('app.media.ic_lucide_chevron_left'))
    .backgroundColor(this.store.palette.groupedCanvas)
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
  get boundGuardianPolicies(): GuardianPolicyBinding[] {
    if (this.guardian === null) {
      return [];
    }
    return [
      {
        policy: this.guardian,
        control: this.currentPermActionBinding('guardian')
      }
    ];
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
        this.guardian = res.data;
        this.store.triggerHapticPreset('success');
      } else {
        this.guardianError = res.errorDetail;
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
        fontColor: this.store.palette.fgSecondary,
        action: () => {
          this.rulesGuard.cancelDeleteConfirm();
        }
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: this.store.palette.statusDanger,
        action: () => {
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
          });
        }
      }
    });
  }

  @Builder
  private renderAddRuleSheet() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.settings_rule_add_title'),
        onClose: () => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.showAddRule = false;
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.ruleFormError.length > 0) {
            Text(this.ruleFormError)
              .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_MD)
          }

          // 1. Decision (Allow / Deny)
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_decision_label'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            Row({ space: OrbitTokens.SPACE_XS }) {
              ForEach(
                this.boundRuleDecisions,
                (row: PermStringOptionBinding) => {
                  Button(
                    row.value === 'allow'
                      ? $r('app.string.settings_rule_decision_allow')
                      : $r('app.string.settings_rule_decision_deny'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonMeta(
                        this.ruleDecision === row.value
                          ? this.store.palette.onAccent
                          : this.store.palette.fgSecondary,
                        this.ruleDecision === row.value
                          ? this.store.palette.accentPrimaryFill
                          : this.store.palette.listCard
                      )
                    )
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .layoutWeight(1)
                    .accessibilityText($r('app.string.settings_rule_decision_a11y', row.value))
                    .onClick(() => {
                      if (!this.isPermActionActive(row.control)) {
                        return;
                      }
                      this.ruleDecision = row.value;
                      this.store.triggerHapticPreset('selection');
                    })
                },
                (row: PermStringOptionBinding) => `rdec_${row.control.renderKey}_${row.value}`
              )
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 2. Tool Kind (localized)
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_tool_label'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            Scroll() {
              Row({ space: OrbitTokens.SPACE_XS }) {
                ForEach(
                  this.boundRuleToolKinds,
                  (row: PermStringOptionBinding) => {
                    Button(this.ruleToolKindLabel(row.value), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(
                          this.ruleToolKind === row.value
                            ? this.store.palette.onAccent
                            : this.store.palette.fgSecondary,
                          this.ruleToolKind === row.value
                            ? this.store.palette.accentPrimaryFill
                            : this.store.palette.listCard
                        )
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 12, right: 12 })
                      .accessibilityText($r('app.string.settings_rule_tool_kind_a11y', row.value))
                      .onClick(() => {
                        if (!this.isPermActionActive(row.control)) {
                          return;
                        }
                        this.ruleToolKind = row.value;
                        this.store.triggerHapticPreset('selection');
                      })
                  },
                  (row: PermStringOptionBinding) => `rtk_${row.control.renderKey}_${row.value}`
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

          // 3. Pattern input
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_pattern_label'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            ForEach(
              [this.currentPermActionBinding('rules_pattern')],
              (ctrl: OrbitSettingsControlBinding) => {
                TextInput({
                  placeholder: this.rulePatternPlaceholder(),
                  text: this.rulePattern
                })
                  .attributeModifier(
                    orbitInputMono(
                      this.store.palette.fgPrimary,
                      this.store.palette.fgMuted,
                      this.store.palette.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_rule_pattern_input_a11y'))
                  .onChange((v: string) => {
                    if (!this.isPermActionActive(ctrl)) {
                      return;
                    }
                    this.rulePattern = v;
                  })
              },
              (ctrl: OrbitSettingsControlBinding) => `rules_pat_${ctrl.renderKey}_${this.ruleToolKind}`
            )
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          ForEach(
            [this.currentPermActionBinding('rules_save')],
            (ctrl: OrbitSettingsControlBinding) => {
              Button($r('app.string.action_save'), { type: ButtonType.Normal, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                )
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .enabled(!this.savingRule && this.rulePattern.trim().length > 0)
                .opacity(!this.savingRule && this.rulePattern.trim().length > 0 ? 1.0 : 0.45)
                .accessibilityText($r('app.string.action_save'))
                .onClick(() => {
                  if (!this.isPermActionActive(ctrl)) {
                    return;
                  }
                  dismissHarmonyKeyboard(this.getUIContext());
                  this.saveNewRule(ctrl);
                })
            },
            (ctrl: OrbitSettingsControlBinding) => `rules_save_${ctrl.renderKey}`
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
    .backgroundColor(this.store.palette.groupedCanvas)
  }

  build() {
    NavDestination() {
      Refresh({ refreshing: $$this.isRefreshing }) {
        List({ space: OrbitTokens.SPACE_MD }) {
          // Guardian Policy (Default Permission Mode lives exclusively in General settings)
          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.settings_guardian_section'), isFirst: true })
          }

          if (this.resolvedHostId().length === 0) {
            ListItem() {
              Text($r('app.string.settings_no_host_selected'))
                .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding(OrbitTokens.SPACE_LG)
                .width('100%')
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            if (this.loadingGuardian && this.guardian === null) {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                  Text($r('app.string.common_loading'))
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
              }
            }

            if (this.guardianError.length > 0) {
              ListItem() {
                Text(this.guardianError)
                  .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .backgroundColor(this.store.palette.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
              }
            }

            if (this.boundGuardianPolicies.length > 0) {
              ForEach(
                this.boundGuardianPolicies,
                (gRow: GuardianPolicyBinding) => {
                  ListItemGroup() {
                    ListItem() {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Text($r('app.string.settings_guardian_enable'))
                          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .layoutWeight(1)
                        Toggle({ type: ToggleType.Switch, isOn: gRow.policy.enabled })
                          .selectedColor(this.store.palette.accentPrimaryFill)
                          .enabled(!this.savingGuardian)
                          .accessibilityText($r('app.string.settings_guardian_enable'))
                          .onChange((val: boolean) => {
                            if (val !== gRow.policy.enabled) {
                              const next = this.cloneGuardianWith('enabled', val);
                              if (next !== null) {
                                this.saveGuardian(next, gRow.control);
                              }
                            }
                          })
                      }
                      .width('100%')
                      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                    }

                    if (gRow.policy.enabled) {
                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text($r('app.string.settings_guardian_max_risk'))
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .layoutWeight(1)
                          ForEach(
                            GUARDIAN_RISK_LEVELS,
                            (lvl: string) => {
                              Button(
                                lvl === 'low'
                                  ? $r('app.string.settings_risk_low')
                                  : $r('app.string.settings_risk_medium'),
                                { type: ButtonType.Capsule, stateEffect: true }
                              )
                                .attributeModifier(
                                  orbitButtonMeta(
                                    gRow.policy.auto_approve_max_risk === lvl
                                      ? this.store.palette.onAccent
                                      : this.store.palette.fgSecondary,
                                    gRow.policy.auto_approve_max_risk === lvl
                                      ? this.store.palette.accentPrimaryFill
                                      : this.store.palette.subtleSurface
                                  )
                                )
                                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                                .enabled(!this.savingGuardian)
                                .accessibilityText(
                                  lvl === 'low'
                                    ? $r('app.string.settings_risk_low')
                                    : $r('app.string.settings_risk_medium')
                                )
                                .onClick(() => {
                                  const next = this.cloneGuardianWith('risk', false, lvl);
                                  if (next !== null) {
                                    this.saveGuardian(next, gRow.control);
                                  }
                                })
                            },
                            (lvl: string) => `grisk_${gRow.control.renderKey}_${lvl}`
                          )
                        }
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                        .alignItems(VerticalAlign.Center)
                      }

                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text($r('app.string.settings_guardian_read_only'))
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .layoutWeight(1)
                          Toggle({ type: ToggleType.Switch, isOn: gRow.policy.allow_read_only_tools })
                            .selectedColor(this.store.palette.accentPrimaryFill)
                            .enabled(!this.savingGuardian)
                            .accessibilityText($r('app.string.settings_guardian_read_only'))
                            .onChange((val: boolean) => {
                              if (val !== gRow.policy.allow_read_only_tools) {
                                const next = this.cloneGuardianWith('read_only', val);
                                if (next !== null) {
                                  this.saveGuardian(next, gRow.control);
                                }
                              }
                            })
                        }
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                      }

                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text($r('app.string.settings_guardian_workspace_tests'))
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .layoutWeight(1)
                          Toggle({ type: ToggleType.Switch, isOn: gRow.policy.allow_workspace_tests })
                            .selectedColor(this.store.palette.accentPrimaryFill)
                            .enabled(!this.savingGuardian)
                            .accessibilityText($r('app.string.settings_guardian_workspace_tests'))
                            .onChange((val: boolean) => {
                              if (val !== gRow.policy.allow_workspace_tests) {
                                const next = this.cloneGuardianWith('tests', val);
                                if (next !== null) {
                                  this.saveGuardian(next, gRow.control);
                                }
                              }
                            })
                        }
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                      }

                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text($r('app.string.settings_guardian_tier2'))
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .layoutWeight(1)
                          Toggle({ type: ToggleType.Switch, isOn: gRow.policy.llm_tier2_enabled })
                            .selectedColor(this.store.palette.accentPrimaryFill)
                            .enabled(!this.savingGuardian)
                            .accessibilityText($r('app.string.settings_guardian_tier2'))
                            .onChange((val: boolean) => {
                              if (val !== gRow.policy.llm_tier2_enabled) {
                                const next = this.cloneGuardianWith('tier2', val);
                                if (next !== null) {
                                  this.saveGuardian(next, gRow.control);
                                }
                              }
                            })
                        }
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                      }
                    }
                  }
                  .backgroundColor(this.store.palette.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
                  .clip(true)
                  .divider({
                    strokeWidth: OrbitTokens.HAIRLINE,
                    color: this.store.palette.hairline,
                    startMargin: OrbitTokens.SPACE_LG,
                    endMargin: OrbitTokens.SPACE_LG
                  })
                },
                (gRow: GuardianPolicyBinding) =>
                  `guard_${gRow.control.renderKey}_${gRow.policy.enabled ? '1' : '0'}_${gRow.policy.auto_approve_max_risk}_${gRow.policy.allow_read_only_tools ? '1' : '0'}_${gRow.policy.allow_workspace_tests ? '1' : '0'}_${gRow.policy.llm_tier2_enabled ? '1' : '0'}`
              )
            }

            // Saved Permission Rules (create via bindSheet modal)
            ListItem() {
              Row({ space: OrbitTokens.SPACE_SM }) {
                Column() {
                  OrbitSectionHeader({ title: $r('app.string.settings_rules_section') })
                }
                .layoutWeight(1)
                ForEach(
                  [this.currentPermActionBinding('rules_toggle_add')],
                  (ctrl: OrbitSettingsControlBinding) => {
                    Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                      .accessibilityText($r('app.string.settings_rule_add_title'))
                      .onClick(() => {
                        if (!this.isPermActionActive(ctrl)) {
                          return;
                        }
                        this.ruleFormError = '';
                        this.showAddRule = true;
                        this.store.triggerHaptic('selection');
                      })
                  },
                  (ctrl: OrbitSettingsControlBinding) => `rules_add_t_${ctrl.renderKey}`
                )
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            }

            if (this.rulesError.length > 0) {
              ListItem() {
                Text(this.rulesError)
                  .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .backgroundColor(this.store.palette.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
              }
            }

            if (this.rules.length === 0 && !this.loadingRules) {
              ListItem() {
                Text($r('app.string.settings_rules_empty'))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
                  .backgroundColor(this.store.palette.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
              }
            } else if (this.boundRuleRows.length > 0) {
              ListItemGroup() {
                ForEach(
                  this.boundRuleRows,
                  (row: PermissionRuleRowBinding) => {
                    ListItem() {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Column({ space: 3 }) {
                          Text(row.rule.pattern)
                            .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(2)
                          Row({ space: 4 }) {
                            Text(
                              row.rule.decision === 'allow'
                                ? $r('app.string.settings_rule_decision_allow')
                                : $r('app.string.settings_rule_decision_deny')
                            )
                              .attributeModifier(
                                orbitTextMeta(
                                  row.rule.decision === 'deny'
                                    ? this.store.palette.statusDanger
                                    : this.store.palette.statusDirect,
                                  FontWeight.Medium
                                )
                              )
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            Text('·')
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            Text(this.ruleToolKindLabel(row.rule.tool_kind))
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            Text('·')
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            Text(
                              row.rule.scope_kind === 'project'
                                ? $r('app.string.settings_rule_scope_project')
                                : $r('app.string.settings_rule_scope_host')
                            )
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          }
                        }
                        .alignItems(HorizontalAlign.Start)
                        .layoutWeight(1)

                        Button($r('app.string.action_delete'), { type: ButtonType.Capsule, stateEffect: true })
                          .attributeModifier(
                            orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.subtleSurface)
                          )
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                          .padding({ left: 10, right: 10 })
                          .accessibilityText($r('app.string.action_delete'))
                          .onClick(() => {
                            this.confirmDeleteRule(row);
                          })
                      }
                      .width('100%')
                      .padding(OrbitTokens.SPACE_LG)
                      .alignItems(VerticalAlign.Center)
                    }
                  },
                  (row: PermissionRuleRowBinding) => `prule_${row.control.renderKey}_${row.rule.id}`
                )
              }
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .clip(true)
              .divider({
                strokeWidth: OrbitTokens.HAIRLINE,
                color: this.store.palette.hairline,
                startMargin: OrbitTokens.SPACE_LG,
                endMargin: OrbitTokens.SPACE_LG
              })
            }
          }
        }
        .width('100%')
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
      }
      .pullToRefresh(true)
      .onRefreshing(() => {
        this.handlePullRefresh();
      })
      .width('100%')
      .height('100%')
      .bindSheet($$this.showAddRule, this.renderAddRuleSheet(), {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        dragBar: true,
        showClose: false,
        radius: { topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 },
        keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
        backgroundColor: this.store.palette.groupedCanvas,
        onWillDismiss: (action: DismissSheetAction) => {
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
    .backButtonIcon($r('app.media.ic_lucide_chevron_left'))
    .backgroundColor(this.store.palette.groupedCanvas)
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
    const res = await this.store.getUsageInsightsScoped(target, days);
    await this.store.fleetStore
      .reloadHostAsync(target)
      .then((): void => {})
      .catch((_err: Object): void => {});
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

  private quotaSemanticColor(usedPercent: number): ResourceColor {
    if (usedPercent > 90) {
      return this.store.palette.statusDanger;
    }
    if (usedPercent >= 70) {
      return this.store.palette.statusWarning;
    }
    return this.store.palette.statusDirect;
  }

  private formatTokenCompact(n: number): string {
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

  private formatUsd(n: number): string {
    const neg = n < 0;
    const fixed = Math.abs(n).toFixed(2);
    const parts = fixed.split('.');
    const intPart = parts[0].replace(/\B(?=(\d{3})+(?!\d))/g, ',');
    return `${neg ? '-' : ''}$${intPart}.${parts[1] ?? '00'}`;
  }

  private usageControlBindings(scopeKey: string): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.resolvedHostId(),
        this.store.hostSelectionEpoch,
        this.rootEpoch,
        this.visibleEpoch,
        scopeKey
      )
    ];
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
      Refresh({ refreshing: $$this.isRefreshing }) {
        List({ space: OrbitTokens.SPACE_MD }) {
          // Period switcher (full width; refresh via pull-to-refresh)
          ListItem() {
            Column() {
              ForEach(
                this.usageControlBindings('usage_period'),
                (binding: OrbitSettingsControlBinding) => {
                  CapsuleSegmentButtonV2({
                    items: this.periodItems,
                    selectedIndex: this.periodIndex,
                    onItemClicked: (idx: number) => {
                      this.selectUsagePeriod(binding, idx);
                    },
                    itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                    itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                    itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                    itemMinHeight: LengthMetrics.vp(36)
                  })
                    .width('100%')
                },
                (binding: OrbitSettingsControlBinding) => `usage_period_${binding.renderKey}`
              )
            }
            .width('100%')
          }

          if (this.resolvedHostId().length === 0) {
            ListItem() {
              Text($r('app.string.settings_no_host_selected'))
                .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding(OrbitTokens.SPACE_LG)
                .width('100%')
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            if (this.loading && this.snapshot === null) {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                  Text($r('app.string.common_loading'))
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
              }
            }

            if (this.errorText.length > 0) {
              ListItem() {
                Text(this.errorText)
                  .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .backgroundColor(this.store.palette.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
              }
            }

            if (this.snapshot !== null) {
              ListItem() {
                OrbitSectionHeader({ title: $r('app.string.settings_usage_summary_section'), isFirst: true })
              }

              ListItemGroup() {
                ListItem() {
                  Row() {
                    Text($r('app.string.settings_usage_total_cost'))
                      .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    Blank()
                    Text(this.formatUsd(this.snapshot.total_cost_usd))
                      .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                }

                ListItem() {
                  Row() {
                    Text($r('app.string.settings_usage_cache_savings'))
                      .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    Blank()
                    Text(this.formatUsd(this.snapshot.total_cache_savings_usd))
                      .attributeModifier(orbitTextMono(this.store.palette.statusDirect))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                }

                ListItem() {
                  Row() {
                    Text($r('app.string.settings_usage_tokens_turns'))
                      .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    Blank()
                    Text(
                      $r(
                        'app.string.settings_usage_tokens_turns_value',
                        this.formatTokenCompact(
                          this.snapshot.total_input_tokens +
                            this.snapshot.total_output_tokens +
                            this.snapshot.total_cache_read_tokens +
                            (this.snapshot.total_cache_write_tokens ?? 0)
                        ),
                        this.snapshot.total_turns
                      )
                    )
                      .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                }
              }
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .clip(true)
              .divider({
                strokeWidth: OrbitTokens.HAIRLINE,
                color: this.store.palette.hairline,
                startMargin: OrbitTokens.SPACE_LG,
                endMargin: OrbitTokens.SPACE_LG
              })

              if (this.snapshot.by_model.length > 0) {
                ListItem() {
                  OrbitSectionHeader({ title: $r('app.string.settings_usage_by_model') })
                }
                ListItemGroup() {
                  ForEach(
                    this.snapshot.by_model.slice(0, 6),
                    (row: UsageModelBreakdownDto) => {
                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Column({ space: 2 }) {
                            Text(row.model)
                              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                            Text(
                              `${formatProviderLabel(row.provider)} · ${this.formatTokenCompact(row.input_tokens + row.output_tokens + row.cache_read_tokens + (row.cache_write_tokens ?? 0))}`
                            )
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          }
                          .alignItems(HorizontalAlign.Start)
                          .layoutWeight(1)

                          Text(this.formatUsd(row.cost_usd))
                            .attributeModifier(orbitTextMono(this.store.palette.fgSecondary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 8, bottom: 8 })
                      }
                    },
                    (row: UsageModelBreakdownDto) => `um_${row.provider}_${row.model}`
                  )
                }
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .clip(true)
                .divider({
                  strokeWidth: OrbitTokens.HAIRLINE,
                  color: this.store.palette.hairline,
                  startMargin: OrbitTokens.SPACE_LG,
                  endMargin: OrbitTokens.SPACE_LG
                })
              }

              if (this.snapshot.by_project.length > 0) {
                ListItem() {
                  OrbitSectionHeader({ title: $r('app.string.settings_usage_by_project') })
                }
                ListItemGroup() {
                  ForEach(
                    this.snapshot.by_project.slice(0, 5),
                    (proj: UsageProjectBreakdownDto) => {
                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Column({ space: 2 }) {
                            Text(basenameOfPath(proj.workspace_cwd) || proj.workspace_cwd)
                              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                            Text(
                              $r(
                                'app.string.settings_usage_tokens_turns_value',
                                this.formatTokenCompact(proj.total_tokens),
                                proj.turns
                              )
                            )
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          }
                          .alignItems(HorizontalAlign.Start)
                          .layoutWeight(1)

                          Text(this.formatUsd(proj.cost_usd))
                            .attributeModifier(orbitTextMono(this.store.palette.fgSecondary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 8, bottom: 8 })
                      }
                    },
                    (proj: UsageProjectBreakdownDto) => `up_${proj.workspace_cwd}`
                  )
                }
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .clip(true)
                .divider({
                  strokeWidth: OrbitTokens.HAIRLINE,
                  color: this.store.palette.hairline,
                  startMargin: OrbitTokens.SPACE_LG,
                  endMargin: OrbitTokens.SPACE_LG
                })
              }

              if (this.snapshot.forecasts.length > 0) {
                ListItem() {
                  OrbitSectionHeader({ title: $r('app.string.settings_usage_forecasts') })
                }
                ListItemGroup() {
                  ForEach(
                    this.snapshot.forecasts,
                    (fc: QuotaDepletionForecastDto) => {
                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Column({ space: 2 }) {
                            Text(`${formatProviderLabel(fc.provider)} · ${fc.window_label}`)
                              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            Text(`${fc.burn_rate_pct_per_hour.toFixed(1)}%/h`)
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          }
                          .alignItems(HorizontalAlign.Start)
                          .layoutWeight(1)

                          Text(`${Math.round(fc.remaining_percent)}%`)
                            .attributeModifier(
                              orbitTextMono(
                                fc.likely_to_exhaust_before_reset
                                  ? this.store.palette.statusWarning
                                  : this.store.palette.statusDirect
                              )
                            )
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 8, bottom: 8 })
                      }
                    },
                    (fc: QuotaDepletionForecastDto) => `fc_${fc.provider}_${fc.window_label}`
                  )
                }
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .clip(true)
                .divider({
                  strokeWidth: OrbitTokens.HAIRLINE,
                  color: this.store.palette.hairline,
                  startMargin: OrbitTokens.SPACE_LG,
                  endMargin: OrbitTokens.SPACE_LG
                })
              }

              if (this.snapshot.daily.length > 0) {
                ListItem() {
                  OrbitSectionHeader({ title: $r('app.string.settings_usage_daily') })
                }
                ListItemGroup() {
                  ForEach(
                    this.snapshot.daily.slice(-7),
                    (pt: UsageDailyPointDto) => {
                      ListItem() {
                        Row() {
                          Text(pt.date)
                            .attributeModifier(orbitTextMono(this.store.palette.fgPrimary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          Blank()
                          Text(
                            `${this.formatTokenCompact(pt.input_tokens + pt.output_tokens + pt.cache_read_tokens + (pt.cache_write_tokens ?? 0))} · ${this.formatUsd(pt.cost_usd)}`
                          )
                            .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        .width('100%')
                        .constraintSize({ minHeight: 40 })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                      }
                    },
                    (pt: UsageDailyPointDto) => `ud_${pt.date}`
                  )
                }
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .clip(true)
                .divider({
                  strokeWidth: OrbitTokens.HAIRLINE,
                  color: this.store.palette.hairline,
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
              if (this.quotas.length === 0) {
                ListItem() {
                  Row() {
                    Text($r('app.string.settings_usage_no_quotas'))
                      .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                }
              } else {
                ForEach(
                  this.quotas,
                  (q: ProviderQuotaDto) => {
                    ListItem() {
                      Column({ space: OrbitTokens.SPACE_SM }) {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          OrbitProviderBrandIcon({ provider: q.provider, iconSize: 16 })
                          Text(formatProviderLabel(q.provider))
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          if (q.account_label !== null && q.account_label.length > 0) {
                            Text(q.account_label)
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .flexShrink(1)
                          }
                          Blank()
                          if (q.credits_remaining !== null) {
                            Text(`$${q.credits_remaining.toFixed(2)}`)
                              .attributeModifier(orbitTextMono(this.store.palette.statusDirect, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          }
                        }
                        .width('100%')
                        .alignItems(VerticalAlign.Center)

                        if (q.error !== null && q.error.length > 0) {
                          Text(q.error)
                            .attributeModifier(orbitTextMeta(this.store.palette.statusWarning))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .width('100%')
                        }

                        if (q.windows.length > 0) {
                          ForEach(
                            q.windows,
                            (win: QuotaWindowDto) => {
                              Column({ space: 5 }) {
                                Row({ space: OrbitTokens.SPACE_SM }) {
                                  Text(win.label)
                                    .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
                                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                    .layoutWeight(1)
                                    .maxLines(1)
                                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                                  if (formatQuotaResetCountdown(win.resets_at).length > 0) {
                                    Text(formatQuotaResetCountdown(win.resets_at))
                                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                      .maxLines(1)
                                  }
                                  Text(`${Math.round(win.used_percent)}%`)
                                    .attributeModifier(
                                      orbitTextMono(this.quotaSemanticColor(win.used_percent), FontWeight.Medium)
                                    )
                                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                                }
                                .width('100%')
                                .alignItems(VerticalAlign.Center)

                                Progress({
                                  value: Math.min(100, Math.max(0, Math.round(win.used_percent))),
                                  total: 100,
                                  type: ProgressType.Linear
                                })
                                  .width('100%')
                                  .color(this.quotaSemanticColor(win.used_percent))
                                  .backgroundColor(this.store.palette.subtleSurface)
                                  .style({ strokeWidth: 4, enableSmoothEffect: !this.store.shellStore.reducedMotion })
                              }
                              .width('100%')
                            },
                            (win: QuotaWindowDto) => `qw_${q.provider}_${win.label}`
                          )
                        }
                      }
                      .width('100%')
                      .padding(OrbitTokens.SPACE_LG)
                    }
                  },
                  (q: ProviderQuotaDto) => `pq_${q.provider}`
                )
              }
            }
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .clip(true)
            .divider({
              strokeWidth: OrbitTokens.HAIRLINE,
              color: this.store.palette.hairline,
              startMargin: OrbitTokens.SPACE_LG,
              endMargin: OrbitTokens.SPACE_LG
            })
          }
        }
        .width('100%')
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      }
      .pullToRefresh(true)
      .onRefreshing(() => {
        this.handlePullRefresh();
      })
      .width('100%')
      .height('100%')
    }
    .title($r('app.string.settings_item_usage_quotas'))
    .backButtonIcon($r('app.media.ic_lucide_chevron_left'))
    .backgroundColor(this.store.palette.groupedCanvas)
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
