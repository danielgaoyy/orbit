import { ConfigurationConstant } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { describe, expect, it } from '@ohos/hypium';
import { OrbitCoreBridge } from '../../../main/ets/model/OrbitCoreBridge';
import { OrbitHarmonyStore } from '../../../main/ets/model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateReason,
  createOrbitAppResumeBus,
  createOrbitAutoRevalidateController,
  shouldRunWithTtl
} from '../../../main/ets/model/OrbitAutoRevalidate';
import {
  OrbitRichBlockModel,
  OrbitStageTurnModel
} from '../../../main/ets/model/viewmodels/OrbitStageModels';
import {
  OrbitStageRow,
  projectTurnToStageRows,
  reconcileStageRowsInPlace
} from '../../../main/ets/model/viewmodels/OrbitStageRows';
import { resolveToolStepSymbol } from '../../../main/ets/components/stage/StageToolRow';
import { OrbitGlyph } from '../../../main/ets/theme/OrbitSymbolFont';
import { OrbitKeyValuePrefsBackend } from '../../../main/ets/model/OrbitPreferences';
import {
  OrbitHapticPreset,
  OrbitNativeHapticDriver,
  normalizeOrbitAppLanguage,
  normalizeOrbitHapticPreset,
  resolveEffectiveOrbitLanguage,
  resolveNativeHapticEffectId,
  triggerNativeHapticWithDriver
} from '../../../main/ets/model/OrbitDeviceBridge';
import {
  orbitApplyAppColorMode,
  orbitApplySystemBarTheme,
  orbitApplyWindowSystemBars,
  orbitBindThemeHandlersForTest,
  orbitIsLegacyThemeMode,
  orbitNormalizeThemeMode,
  orbitSetThemeModePreference
} from '../../../main/ets/model/OrbitWindowTheme';
import { DARK_PALETTE, LIGHT_PALETTE } from '../../../main/ets/theme/OrbitTokens';
import { OrbitTheme, OrbitTokens } from '../../../main/ets/theme/OrbitTheme';
import {
  ORBIT_APPEARANCE_MODES,
  ORBIT_SETTINGS_GROUPS,
  OrbitMcpRowBinding,
  OrbitMemoryCwdOptionBinding,
  OrbitMemoryRowBinding,
  OrbitPluginRowBinding,
  OrbitSettingsRequestGuard,
  OrbitSettingsSearchHit,
  applySettledMcpToggle,
  applySettledMemoryConfirm,
  applySettledMemoryDelete,
  applySettledPluginToggle,
  canSettleMcpRowWrite,
  canSettleMemoryRowWrite,
  canSettlePluginRowWrite,
  createMemoryCwdOptionBinding,
  createSettingsControlBinding,
  isMcpRowBindingActive,
  isMemoryCwdOptionBindingActive,
  isMemoryRowBindingActive,
  isPluginRowBindingActive,
  isSettingsControlBindingActive,
  localizeSettingsSearchGroup,
  localizeSettingsSearchTitle,
  migrateLegacyAppearanceMode,
  resolveEffectiveMemoryCwd,
  resolveHostScopedExtensionCwdPure,
  resolveOrbitAppearanceIndex,
  resolveOrbitSettingsInitialDestination,
  searchOrbitSettings
} from '../../../main/ets/components/settings/OrbitSettingsNavModel';
import {
  buildMobileBreakdownRows,
  buildMobileSpendOverview,
  parseQuotaCountdownSpec,
  projectMobileQuotas
} from '../../../main/ets/components/settings/OrbitSettingsUsageModel';
import { OrbitSidePanelStore } from '../../../main/ets/model/stores/OrbitSidePanelStore';
import { normalizeEffortSliderSlug } from '../../../main/ets/components/composer/OrbitEffortSliderLogic';
import { resolveLocalizedSlashCommandDesc } from '../../../main/ets/components/composer/ComposerDispatchLogic';
import {
  ExternalMcpServerRecordDto,
  InstalledPluginDto,
  OrbitScopedActionOutcome,
  ProjectMemoryItemDto,
  StartDagWorkflowRequestDto,
  StartMonitorWatchRequestDto,
  UpdatePushPreferencesRequestDto,
  ProviderQuotaDto,
  QuotaDepletionForecastDto,
  UsageInsightsSnapshotDto,
  isHostConnectionConnecting,
  isHostConnectionOnline,
  shouldConnectHostOnRefresh
} from '../../../main/ets/model/OrbitTypes';

interface DeferredStringResult {
  promise: Promise<string>;
  resolve: (value: string) => void;
  reject: (err: Error) => void;
}

class AutoRevalidateFakeTimer {
  public fakeNow: number = 100_000;
  public nextTimerId: number = 1;
  public activeTimerId: number | null = null;
  public intervalCb: (() => void) | null = null;
  public clearCount: number = 0;
  public deferredRun: DeferredStringResult | null = null;
  public throwOnce: boolean = false;
  public skipFlag: boolean = false;

  public tick(): void {
    const cb = this.intervalCb;
    if (cb !== null) {
      cb();
    }
  }
}

function createDeferredString(): DeferredStringResult {
  let resFn: (value: string) => void = (_v: string) => {};
  let rejFn: (err: Error) => void = (_e: Error) => {};
  const promise = new Promise<string>((resolve: (v: string) => void, reject: (e: Error) => void) => {
    resFn = resolve;
    rejFn = reject;
  });
  return { promise: promise, resolve: resFn, reject: rejFn };
}

class FakePr6CoreBridge extends OrbitCoreBridge {
  public fleetJson: string = '{"revision":1,"hosts":[],"projects":[],"total_pending_approvals":0}';
  public sidebarJson: string = '{"revision":1,"projects":[],"launchpad_projects":[],"needs_attention":[],"pinned_conversations":[]}';
  public exportPairCalls: string[] = [];
  public exportPairResult: string = 'orbit://pair/test-payload-pr6';
  public exportPairError: string = '';

  public applyRelayCalls: string[] = [];
  public applyRelayResult: number = 2;

  public usageCalls: string[] = [];
  public usageJsonByHost: Map<string, string> = new Map<string, string>();
  public usageDeferredByHost: Map<string, DeferredStringResult> = new Map<string, DeferredStringResult>();
  public usageError: string = '';

  public listMcpCalls: string[] = [];
  public listMcpJson: string = '[{"id":"orbit_user:fs","name":"filesystem","scope":"orbit_user","transport":{"kind":"stdio","command":"npx","args":["-y","fs"]},"env_keys":[],"masked_env":{},"masked_headers":{},"enabled":true,"editable":true,"source_path":"~/.orbit/mcp.json","last_probe":null}]';
  public toggleMcpCalls: string[] = [];
  public toggleMcpError: string = '';

  public listSkillsCalls: string[] = [];
  public listSkillsJson: string = '[{"id":"orbit_user:review","slug":"review","name":"Review","description":"PR review","source":"orbit_user","path":"~/.orbit/skills/review/SKILL.md","enabled":true,"editable":true,"triggers":[],"allowed_tools":[],"has_scripts":false,"has_references":false,"approx_tokens":320,"updated_at_ms":1000,"argument_hint":null,"is_command":false}]';

  public listMemoriesCalls: string[] = [];
  public listMemoriesJson: string = '[{"id":"mem-1","workspace_root":"/repo","title":"Use tokens","content":"Use $r app.color","category":"convention","status":"hypothesis","confidence":0.9,"file_paths":[],"tags":[],"source_provider":"claude","source_agent_id":"ag-1","source_path":null,"access_count":1,"created_at_ms":1,"updated_at_ms":1,"last_accessed_ms":1}]';
  public confirmMemoryCalls: string[] = [];
  public confirmMemoryError: string = '';
  public deleteMemoryCalls: string[] = [];
  public deleteMemoryError: string = '';

  public listPluginsCalls: string[] = [];
  public listPluginsResponseJson: string = '[{"manifest":{"id":"orbit-lint","name":"Orbit Lint","version":"1.0.0","description":"Lint","author":"Orbit","wasm_entry":"plugin.wasm","capabilities":{"fs_read_globs":[],"http_domains":[],"hook_events":[]},"mcp_ops":[],"ui_slots":[]},"enabled":true}]';
  public setPluginEnabledCalls: string[] = [];
  public setPluginEnabledError: string = '';

  public getSandboxCalls: string[] = [];
  public getSandboxResponseJson: string = '{"mode":"workspace_write","writable_roots":["/repo"],"denied_read_paths":["~/.ssh"],"allow_network":false,"allowed_domains":[],"denied_domains":[]}';
  public getSandboxError: string = '';

  public testPushCalls: string[] = [];
  public testPushError: string = '';
  public testPushResult: string = '{"attempted":1,"delivered":1,"detail":"sent"}';
  public pushWrite: string = '';
  public pushHost: string = '';
  public failPushWrite: boolean = false;
  public workflowRequest: string = '';
  public monitorRequest: string = '';
  public scheduleReply: DeferredStringResult = createDeferredString();
  public peerError: string = '';
  public manualUnlock: boolean = false;
  public switchAgentProviderCalls: string[] = [];
  public setAgentConfigCalls: string[] = [];
  public setAgentFastModeCalls: string[] = [];
  public fallbackCatalogByProvider: Map<string, string> = new Map<string, string>();
  public fallbackCatalogCalls: number = 0;
  public deferredHostDetailResolvers: Array<(json: string) => void> = [];
  public deferHostDetailAsync: boolean = false;
  public hostDetailByHost: Map<string, string> = new Map<string, string>();

  public connectAllCalls: number = 0;
  public connectHostCalls: string[] = [];
  public refreshHostCalls: string[] = [];
  public openTimelineCalls: string[] = [];
  public fetchWorkspaceFilesCalls: string[] = [];
  public fetchGitStatusCalls: string[] = [];
  public refreshQuotasCalls: string[] = [];
  public backgroundAsyncCalls: number = 0;
  public networkStateCalls: string[] = [];
  public memoryPressureCalls: number[] = [];
  public sideQuestionReqPayloads: string[] = [];
  public sideQuestionCallbacks: Array<(err: Error | null, payloadJson: string) => void> = [];
  public warmSideSessionPayloads: string[] = [];
  public resetSideThreadCalls: string[] = [];

  constructor() {
    super(null, false);
  }

  public override subscribeEvents(_callback: (err: Error | null, payloadJson: string) => void): void {}
  public override fallbackProviderCatalogsJson(): string { return '[]'; }
  public override fallbackProviderCatalogJson(provider: string): string {
    this.fallbackCatalogCalls += 1;
    return this.fallbackCatalogByProvider.get(provider) ?? 'null';
  }
  public override markAgentSeen(_hostId: string, _agentId: string, _seq: number): void {}
  public override slashCommandsJson(_platform?: string | null, _query?: string | null): string { return '[]'; }
  public override cloudSyncStatusJson(): string {
    return '{"enabled":false,"configured":false,"state":"signed_out","device_id":"","last_sync_at":null,"last_error":null}';
  }
  public override fleetOverviewJson(): string { return this.fleetJson; }
  public override async fleetOverviewJsonAsync(): Promise<string> { return this.fleetJson; }
  public override fleetSidebarByRequestJson(_reqJson: string): string { return this.sidebarJson; }
  public override async fleetSidebarByRequestJsonAsync(_reqJson: string): Promise<string> { return this.sidebarJson; }
  public override hostDetailJson(hostId: string): string {
    return this.hostDetailByHost.get(hostId) ?? 'null';
  }
  public override async hostDetailJsonAsync(hostId: string): Promise<string> {
    if (this.deferHostDetailAsync) {
      return await new Promise<string>((resolve: (value: string) => void): void => {
        this.deferredHostDetailResolvers.push(resolve);
      });
    }
    return this.hostDetailByHost.get(hostId) ?? 'null';
  }
  public override switchAgentProvider(
    hostId: string,
    agentId: string,
    provider: string,
    model: string | null,
    effort: string | null,
    mode: string | null
  ): void {
    this.switchAgentProviderCalls.push(
      `${hostId}|${agentId}|${provider}|${model ?? ''}|${effort ?? ''}|${mode ?? ''}`
    );
  }
  public override setAgentConfig(
    hostId: string,
    agentId: string,
    model: string | null,
    effort: string | null,
    fastMode?: boolean | null
  ): void {
    const fastSuffix = fastMode !== undefined && fastMode !== null ? `|fast=${fastMode ? 1 : 0}` : '';
    this.setAgentConfigCalls.push(`${hostId}|${agentId}|${model ?? ''}|${effort ?? ''}${fastSuffix}`);
  }
  public override setAgentFastMode(hostId: string, agentId: string, fastMode: boolean): void {
    this.setAgentFastModeCalls.push(`${hostId}|${agentId}|${fastMode ? 1 : 0}`);
  }
  public override connectAllHosts(): void { this.connectAllCalls += 1; }
  public override connectHost(hostId: string): void { this.connectHostCalls.push(hostId); }
  public override refreshHost(hostId: string): void { this.refreshHostCalls.push(hostId); }
  public override openAgentTimeline(hostId: string, agentId: string): void {
    this.openTimelineCalls.push(`${hostId}|${agentId}`);
  }
  public override async openAgentTimelineAsync(hostId: string, agentId: string): Promise<boolean> {
    this.openAgentTimeline(hostId, agentId);
    return true;
  }
  public override async prewarmAgentTimelineAsync(
    _hostId: string,
    _agentId: string,
    _fetchRemote: boolean,
    _warmStageCache: boolean
  ): Promise<boolean> {
    return false;
  }
  public override prewarmProviderSubagentTimeline(
    _hostId: string,
    _parentAgentId: string,
    _subagentId: string,
    _onlyIfEmpty: boolean
  ): boolean {
    return false;
  }
  public override fetchWorkspaceFiles(hostId: string, cwd: string): void {
    this.fetchWorkspaceFilesCalls.push(`${hostId}|${cwd}`);
  }
  public override workspaceFilesJson(_hostId: string, _cwd: string): string { return '[]'; }
  public override fetchGitStatus(hostId: string, cwd: string): void {
    this.fetchGitStatusCalls.push(`${hostId}|${cwd}`);
  }
  public override fetchGitDiff(
    _hostId: string,
    _cwd: string,
    _path: string | null | undefined,
    _staged: boolean
  ): void {}
  public override gitReviewJson(
    _hostId: string,
    _cwd: string,
    _path?: string | null,
    _staged?: boolean | null
  ): string { return 'null'; }
  public override refreshQuotas(hostId: string): void {
    this.refreshQuotasCalls.push(hostId);
  }
  public override async onAppBackgroundAsync(): Promise<void> {
    this.backgroundAsyncCalls += 1;
  }
  public override onNetworkStateChanged(isOnline: boolean, isCellular: boolean): void {
    this.networkStateCalls.push(`${isOnline ? '1' : '0'}:${isCellular ? 'cell' : 'wifi'}`);
  }
  public override onMemoryPressure(level: number): void {
    this.memoryPressureCalls.push(level);
  }
  public override refreshProviderModels(_hostId: string, _force?: boolean): void {}
  public override async warmSideSessionJson(reqJson: string): Promise<string> {
    this.warmSideSessionPayloads.push(reqJson);
    return '{}';
  }
  public override async resetSideQuestionThread(
    hostId: string,
    agentId: string | null,
    cwd: string,
    clearHistory: boolean
  ): Promise<void> {
    this.resetSideThreadCalls.push(`${hostId}|${agentId ?? ''}|${cwd}|${clearHistory ? '1' : '0'}`);
  }
  public override async cancelSideQuestion(_hostId: string, _requestId: string): Promise<void> {}
  public override async askSideQuestionAsync(
    reqJson: string,
    onEvent: (err: Error | null, payloadJson: string) => void
  ): Promise<string> {
    this.sideQuestionReqPayloads.push(reqJson);
    this.sideQuestionCallbacks.push(onEvent);
    return `sq_req_${this.sideQuestionReqPayloads.length}`;
  }
  public override resolveModelSelectionJson(reqJson: string): string {
    const parsed = JSON.parse(reqJson) as Record<string, string | null>;
    const prov = parsed['provider'] ?? 'antigravity';
    const desiredModel = parsed['desired_model'] ?? '';
    const desiredEffort = parsed['desired_effort'] ?? '';
    const modelId = desiredModel.length > 0 ? desiredModel : (prov === 'codex' ? 'gpt-5.4' : 'claude-sonnet-4-6');
    const effort = desiredEffort.length > 0 ? desiredEffort : 'high';
    return `{"provider":"${prov}","catalog":{"provider":"${prov}","configured_default_model":"${modelId}","configured_default_effort":"${effort}","models":[]},"selected_model_id":"${modelId}","selected_model_label":"${modelId}","selected_effort":"${effort}","selected_effort_label":"${effort}","thinking_options":[]}`;
  }
  public override async discoverFleetRouterHostsJson(): Promise<string> { return '[]'; }
  public override async getFleetMeshSnapshotJson(): Promise<string> { return '{}'; }

  public override exportHostPairingUri(hostId: string): string {
    this.exportPairCalls.push(hostId);
    if (this.exportPairError.length > 0) {
      throw new Error(this.exportPairError);
    }
    return this.exportPairResult;
  }

  public override applyRelayToFleet(rawRelayUrl: string): number {
    this.applyRelayCalls.push(rawRelayUrl);
    return this.applyRelayResult;
  }

  public override async getUsageInsightsJson(hostId: string, days: number): Promise<string> {
    this.usageCalls.push(`${hostId}:${days}`);
    if (this.usageError.length > 0) {
      throw new Error(this.usageError);
    }
    const deferred = this.usageDeferredByHost.get(hostId);
    if (deferred !== undefined) {
      return await deferred.promise;
    }
    const custom = this.usageJsonByHost.get(hostId);
    if (custom !== undefined) {
      return custom;
    }
    return `{"days":${days},"total_cost_usd":2.5,"total_cache_savings_usd":0.4,"total_input_tokens":50000,"total_output_tokens":10000,"total_cache_read_tokens":20000,"total_turns":8,"daily":[],"by_model":[],"by_project":[],"forecasts":[]}`;
  }

  public override async listExternalMcpServersJson(hostId: string, cwd?: string | null): Promise<string> {
    this.listMcpCalls.push(`${hostId}|${cwd ?? ''}`);
    return this.listMcpJson;
  }

  public override async toggleExternalMcpServerJson(
    hostId: string,
    serverId: string,
    enabled: boolean,
    cwd?: string | null
  ): Promise<void> {
    this.toggleMcpCalls.push(`${hostId}|${serverId}|${enabled ? '1' : '0'}|${cwd ?? ''}`);
    if (this.toggleMcpError.length > 0) {
      throw new Error(this.toggleMcpError);
    }
  }

  public override async listManagedSkillsJson(hostId: string, cwd?: string | null): Promise<string> {
    this.listSkillsCalls.push(`${hostId}|${cwd ?? ''}`);
    return this.listSkillsJson;
  }

  public override async listProjectMemoriesJson(hostId: string, cwd: string, limit: number): Promise<string> {
    this.listMemoriesCalls.push(`${hostId}|${cwd}|${limit}`);
    return this.listMemoriesJson;
  }

  public override async confirmProjectMemoryJson(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<void> {
    this.confirmMemoryCalls.push(`${hostId}|${memoryId}|${cwd ?? ''}`);
    if (this.confirmMemoryError.length > 0) {
      throw new Error(this.confirmMemoryError);
    }
  }

  public override async deleteProjectMemoryJson(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<void> {
    this.deleteMemoryCalls.push(`${hostId}|${memoryId}|${cwd ?? ''}`);
    if (this.deleteMemoryError.length > 0) {
      throw new Error(this.deleteMemoryError);
    }
  }

  public override async listPluginsJson(hostId: string): Promise<string> {
    this.listPluginsCalls.push(hostId);
    return this.listPluginsResponseJson;
  }

  public override async setPluginEnabledJson(
    hostId: string,
    pluginId: string,
    enabled: boolean
  ): Promise<void> {
    this.setPluginEnabledCalls.push(`${hostId}|${pluginId}|${enabled ? '1' : '0'}`);
    if (this.setPluginEnabledError.length > 0) {
      throw new Error(this.setPluginEnabledError);
    }
  }

  public override async getSandboxConfigJson(hostId: string): Promise<string> {
    this.getSandboxCalls.push(hostId);
    if (this.getSandboxError.length > 0) {
      throw new Error(this.getSandboxError);
    }
    return this.getSandboxResponseJson;
  }

  public override async listPushDevicesJson(hostId: string): Promise<string> {
    this.pushHost = hostId;
    return '{"preferences":{"enabled":true,"notify_permission_required":true,"notify_turn_completed":true,' +
      '"notify_agent_error":true,"notify_goal_finished":false,"notify_timer_fired":true,' +
      '"include_message_preview":false,"quiet_hours_enabled":true,"quiet_start_hour":21,"quiet_end_hour":6,' +
      '"push_gateway_url":"https://example.com/push","has_gateway_auth_token":true}}';
  }

  public override async updatePushPreferencesJson(hostId: string, reqJson: string): Promise<string> {
    if (this.failPushWrite || hostId !== this.pushHost) {
      throw new Error('push update rejected');
    }
    this.pushWrite = reqJson;
    return reqJson;
  }

  public override async startWorkflowJson(reqJson: string): Promise<string> {
    this.workflowRequest = reqJson;
    return '{}';
  }

  public override async createMonitorJson(reqJson: string): Promise<string> {
    this.monitorRequest = reqJson;
    return '{}';
  }

  public override async createScheduleConfirmedJson(_reqJson: string): Promise<string> {
    return await this.scheduleReply.promise;
  }

  public override async sendPromptWithMeta(
    _hostId: string, _agentId: string, _prompt: string, _displayPrompt?: string | null,
    _badgesJson?: string | null, _messageId?: string | null
  ): Promise<void> {
    if (this.peerError.length > 0) {
      throw new Error(this.peerError);
    }
  }

  public override async cloudSyncEnableManualPassphraseJson(passphrase: string): Promise<string> {
    this.manualUnlock = passphrase === 'test-only passphrase';
    return '{"state":"ready","instant_unlock_enabled":false}';
  }

  public override async cloudSyncSetManualPassphraseModeJson(manual: boolean): Promise<string> {
    this.manualUnlock = manual;
    return '{"state":"ready","instant_unlock_enabled":true}';
  }

  public override async testPushNotificationJson(hostId: string, deviceId: string | null): Promise<string> {
    this.testPushCalls.push(`${hostId}|${deviceId}`);
    if (this.testPushError.length > 0) {
      throw new Error(this.testPushError);
    }
    return this.testPushResult;
  }
}

class InMemoryPr6PrefsBackend implements OrbitKeyValuePrefsBackend {
  public readonly backing: Map<string, string> = new Map<string, string>();
  public putCount: number = 0;
  public flushCount: number = 0;

  public getStringSync(key: string, defaultValue: string): string {
    const val = this.backing.get(key);
    return val !== undefined ? val : defaultValue;
  }

  public putStringSync(key: string, value: string): void {
    this.putCount += 1;
    this.backing.set(key, value);
  }

  public async flushAsync(): Promise<void> {
    this.flushCount += 1;
  }
}

function createPr6TestStore(bridge: FakePr6CoreBridge): OrbitHarmonyStore {
  const store = new OrbitHarmonyStore();
  store.initializeWithTestBridge(bridge);
  return store;
}

export default function orbitPr6Test(): void {
  describe('OrbitPr6SettingsAndPolishSuite', () => {
    it('saves message previews only after the bound host accepts the complete preferences', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      const initial = await store.loadPushPreferencesScoped('h1');
      expect(initial.data?.include_message_preview).assertFalse();
      const saved = await store.updatePushPreferences('h1', 'preview', true);
      expect(saved.data?.include_message_preview).assertTrue();
      const req = JSON.parse(bridge.pushWrite) as UpdatePushPreferencesRequestDto;
      expect(bridge.pushHost).assertEqual('h1');
      expect(req.preferences.include_message_preview).assertTrue();
      expect(req.preferences.notify_goal_finished).assertFalse();
      expect(req.preferences.quiet_hours_enabled).assertTrue();
      expect(req.preferences.quiet_start_hour).assertEqual(21);
      expect(req.preferences.quiet_end_hour).assertEqual(6);
      expect(req.preferences.push_gateway_url).assertEqual('https://example.com/push');
      expect(req.keep_existing_gateway_token).assertTrue();
      expect(store.getPushPreferencesForHost('h2').include_message_preview).assertFalse();

      bridge.failPushWrite = true;
      const failed = await store.updatePushPreferences('h1', 'preview', false);
      expect(failed.ok).assertFalse();
      expect(failed.errorDetail).assertContain('push update rejected');
      expect(store.getPushPreferencesForHost('h1').include_message_preview).assertTrue();
      const local = await store.updatePushPreferences('', 'timers', false);
      expect(local.data?.notify_timer_fired).assertFalse();
      expect(store.getPushPreferencesForHost('h1').notify_timer_fired).assertTrue();
    });

    it('reports an undelivered test push even when the RPC succeeds', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      bridge.testPushResult = '{"attempted":0,"delivered":0,"detail":"No enabled registered push devices"}';
      const result = await store.sendTestPushNotificationScoped('h1');
      expect(result.ok).assertFalse();
      expect(result.errorDetail).assertContain('No enabled registered push devices');
    });

    it('uses the passphrase enrollment RPC to turn off instant unlock', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      expect(await store.setCloudSyncUnlockMode('test-only passphrase')).assertTrue();
      expect(bridge.manualUnlock).assertTrue();
      expect(store.cloudSyncStatus?.instant_unlock_enabled).assertFalse();
      expect(await store.setCloudSyncUnlockMode(null)).assertTrue();
      expect(bridge.manualUnlock).assertFalse();
      expect(store.cloudSyncStatus?.instant_unlock_enabled).assertTrue();
    });

    it('submits workflow templates and distinguishes monitor commands from log patterns', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      expect(await store.startScopedDagWorkflow('h1', '/repo', 'check', 'verify')).assertTrue();
      const workflow = JSON.parse(bridge.workflowRequest) as StartDagWorkflowRequestDto;
      expect(workflow.steps[0].prompt_template).assertEqual('verify');
      expect(await store.createScopedMonitorWatch('h1', 'a', 'logs', 'log_file_tail', 'x.log', null)).assertFalse();
      expect(bridge.monitorRequest).assertEqual('');
      expect(await store.createScopedMonitorWatch('h1', 'a', 'logs', 'log_file_tail', 'x.log', 'FAIL')).assertTrue();
      const log = JSON.parse(bridge.monitorRequest) as StartMonitorWatchRequestDto;
      expect(log.kind.pattern).assertEqual('FAIL');
      expect(log.parse_command_line).assertFalse();
      expect(await store.createScopedMonitorWatch('h1', 'a', 'cmd', 'command_stream', 'tail -f x.log', null)).assertTrue();
      const command = JSON.parse(bridge.monitorRequest) as StartMonitorWatchRequestDto;
      expect(command.kind.command).assertEqual('tail -f x.log');
      expect(command.parse_command_line).assertTrue();
    });

    it('returns schedule and peer failures to the originating view without global toasts', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      store.toastResource = null;
      store.toastMessage = '';
      const pending = store.createScopedSchedule('h1', '/repo', 'check', '61 4 * * *', 'verify', false);
      bridge.scheduleReply.reject(new Error('invalid minute 61'));
      const failed = await pending;
      expect(failed.ok).assertFalse();
      expect(failed.errorDetail).assertContain('invalid minute 61');
      bridge.scheduleReply = createDeferredString();
      const retry = store.createScopedSchedule('h1', '/repo', 'check', '0 4 * * *', 'verify', false);
      bridge.scheduleReply.resolve('{"schedule_id":"s1"}');
      expect((await retry).ok).assertTrue();
      bridge.peerError = 'peer offline';
      const send = await store.steerScopedAgent('h1', 'a', 'hello');
      expect(send.ok).assertFalse();
      expect(send.errorDetail).assertContain('peer offline');
      bridge.peerError = '';
      expect((await store.steerScopedAgent('h1', 'a', 'hello')).ok).assertTrue();
      expect(store.toastMessage).assertEqual('');
      expect(store.toastResource === null).assertTrue();
    });

    it('covers all 11 Tier-2 store RPCs with structured outcomes and zero global toast pollution', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      store.toastMessage = '';
      store.lastError = '';

      // 1. exportHostPairingUriScoped
      const pairOk = store.exportHostPairingUriScoped('h1');
      expect(pairOk.ok).assertTrue();
      expect(pairOk.data).assertEqual('orbit://pair/test-payload-pr6');
      expect(bridge.exportPairCalls[0]).assertEqual('h1');

      bridge.exportPairError = 'no pairing secret';
      const pairFail = store.exportHostPairingUriScoped('h1');
      expect(pairFail.ok).assertFalse();
      expect(pairFail.errorDetail).assertContain('no pairing secret');
      expect(store.toastMessage).assertEqual('');
      expect(store.lastError).assertEqual('');
      bridge.exportPairError = '';

      // 2. getUsageInsightsScoped
      const usageRes = await store.getUsageInsightsScoped('h1', 30);
      expect(usageRes.ok).assertTrue();
      expect(usageRes.data !== null).assertTrue();
      expect(usageRes.data!.days).assertEqual(30);
      expect(bridge.usageCalls[0]).assertEqual('h1:30');

      // 3 & 4. listExternalMcpServersScoped & toggleExternalMcpServerScoped
      const mcpList = await store.listExternalMcpServersScoped('h1', '/repo');
      expect(mcpList.ok).assertTrue();
      expect(mcpList.data!.length).assertEqual(1);
      expect(mcpList.data![0].name).assertEqual('filesystem');

      const mcpToggle = await store.toggleExternalMcpServerScoped('h1', 'orbit_user:fs', false, '/repo');
      expect(mcpToggle.ok).assertTrue();
      expect(bridge.toggleMcpCalls[0]).assertEqual('h1|orbit_user:fs|0|/repo');

      bridge.toggleMcpError = 'host disconnected';
      const mcpToggleFail = await store.toggleExternalMcpServerScoped('h1', 'orbit_user:fs', true, null);
      expect(mcpToggleFail.ok).assertFalse();
      expect(store.toastMessage).assertEqual('');
      bridge.toggleMcpError = '';

      // 5. listManagedSkillsScoped
      const skillsRes = await store.listManagedSkillsScoped('h1', '/repo');
      expect(skillsRes.ok).assertTrue();
      expect(skillsRes.data!.length).assertEqual(1);
      expect(skillsRes.data![0].slug).assertEqual('review');

      // 6, 7 & 8. listProjectMemoriesScoped, confirmProjectMemoryScoped, deleteProjectMemoryScoped
      const memList = await store.listProjectMemoriesScoped('h1', '/repo', 50);
      expect(memList.ok).assertTrue();
      expect(memList.data!.length).assertEqual(1);
      expect(bridge.listMemoriesCalls[0]).assertEqual('h1|/repo|50');

      const memConfirm = await store.confirmProjectMemoryScoped('h1', 'mem-1', '/repo');
      expect(memConfirm.ok).assertTrue();
      expect(bridge.confirmMemoryCalls[0]).assertEqual('h1|mem-1|/repo');

      const memDelete = await store.deleteProjectMemoryScoped('h1', 'mem-1', '/repo');
      expect(memDelete.ok).assertTrue();
      expect(bridge.deleteMemoryCalls[0]).assertEqual('h1|mem-1|/repo');

      // 9 & 10. listPluginsScoped & setPluginEnabledScoped
      const pluginsRes = await store.listPluginsScoped('h1');
      expect(pluginsRes.ok).assertTrue();
      expect(pluginsRes.data!.length).assertEqual(1);
      expect(pluginsRes.data![0].manifest.id).assertEqual('orbit-lint');

      const pluginToggle = await store.setPluginEnabledScoped('h1', 'orbit-lint', false);
      expect(pluginToggle.ok).assertTrue();
      expect(bridge.setPluginEnabledCalls[0]).assertEqual('h1|orbit-lint|0');

      // 11. getSandboxConfigScoped (both active policy and null default)
      const sandboxRes = await store.getSandboxConfigScoped('h1');
      expect(sandboxRes.ok).assertTrue();
      expect(sandboxRes.data !== null).assertTrue();
      expect(sandboxRes.data!.mode).assertEqual('workspace_write');

      bridge.getSandboxResponseJson = 'null';
      const sandboxNull = await store.getSandboxConfigScoped('h1');
      expect(sandboxNull.ok).assertTrue();
      expect(sandboxNull.data === null).assertTrue();

      // Fleet Relay one-click sync
      const relayRes = store.applyRelayToFleetScoped('wss://relay.orbit.dev');
      expect(relayRes.ok).assertTrue();
      expect(relayRes.data).assertEqual(2);
      expect(bridge.applyRelayCalls[0]).assertEqual('wss://relay.orbit.dev');

      // Zero global toast/lastError pollution across all 11+ scoped actions
      expect(store.toastMessage).assertEqual('');
      expect(store.lastError).assertEqual('');
    });

    it('enforces three-group Navigation settings architecture and zero Sheet-inside-Sheet routing', 0, () => {
      expect(ORBIT_SETTINGS_GROUPS.length).assertEqual(3);
      expect(ORBIT_SETTINGS_GROUPS[0].id).assertEqual('preferences');
      expect(ORBIT_SETTINGS_GROUPS[1].id).assertEqual('fleet_sync');
      expect(ORBIT_SETTINGS_GROUPS[2].id).assertEqual('agents_safety');

      expect(resolveOrbitSettingsInitialDestination('router_mesh')).assertEqual('agents_models');
      expect(resolveOrbitSettingsInitialDestination('push_settings')).assertEqual('notifications');
      expect(resolveOrbitSettingsInitialDestination('add_host')).assertEqual('pair_host');
      expect(resolveOrbitSettingsInitialDestination('archived')).assertEqual('archived_sessions');
      expect(resolveOrbitSettingsInitialDestination('unknown_route')).assertEqual('');
      expect(ORBIT_SETTINGS_GROUPS[1].destinations.indexOf('archived_sessions') >= 0).assertTrue();
      const zhArchivedHits = searchOrbitSettings('归档', true, true);
      expect(zhArchivedHits.some((h) => h.entry.destination === 'archived_sessions')).assertTrue();
      const enArchivedHits = searchOrbitSettings('archived', true, true);
      expect(enArchivedHits.some((h) => h.entry.destination === 'archived_sessions')).assertTrue();
      const jaArchivedHits = searchOrbitSettings('アーカイブ', true, true);
      expect(jaArchivedHits.some((h) => h.entry.destination === 'archived_sessions')).assertTrue();

      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      store.fleetStore.setSelectedHostId('h1');

      // Personal Agent & Mesh routes directly into full-screen Settings Navigation stack (no bottom drawer!)
      store.openRouterMeshSheet();
      const route = store.shellStore.modalRoute;
      expect(route !== null).assertTrue();
      expect(route!.kind).assertEqual('host_settings');
      expect(route!.initialPath).assertEqual('personal_agent');
      expect(store.shellStore.isFullScreenPagePresented).assertTrue();
      expect(store.shellStore.isStandardSheetPresented).assertFalse();
      expect(store.shellStore.activeSerializedHostKind).assertEqual('fullscreen');

      // Inner subpage back handler pops subpage before dismissing full-screen Settings
      let subpagePopped = false;
      const backHandler = (): boolean => {
        if (!subpagePopped) {
          subpagePopped = true;
          return true;
        }
        return false;
      };
      store.shellStore.setFullScreenSubpageBackHandler(backHandler);
      expect(store.handlePageBackPress()).assertTrue();
      expect(subpagePopped).assertTrue();
      expect(store.shellStore.isFullScreenPagePresented).assertTrue();
      store.shellStore.clearFullScreenSubpageBackHandler(backHandler);

      store.openHostSettings('mcp', 'h2');
      const nextRoute = store.shellStore.pendingModalRoute ?? store.shellStore.modalRoute;
      expect(nextRoute !== null).assertTrue();
      expect(nextRoute!.kind).assertEqual('host_settings');
      expect(nextRoute!.initialPath).assertEqual('mcp');
      expect(nextRoute!.hostId).assertEqual('h2');
      expect(store.shellStore.isFullScreenPagePresented).assertTrue();
      expect(store.shellStore.isStandardSheetPresented).assertFalse();
    });

    it('restricts Appearance strictly to System / Light / Dark and migrates legacy graphite/oled safely', 0, () => {
      expect(ORBIT_APPEARANCE_MODES.length).assertEqual(3);
      expect(ORBIT_APPEARANCE_MODES.includes('graphite')).assertFalse();
      expect(ORBIT_APPEARANCE_MODES.includes('oled')).assertFalse();

      expect(orbitIsLegacyThemeMode('graphite')).assertTrue();
      expect(orbitIsLegacyThemeMode('OLED')).assertTrue();
      expect(orbitIsLegacyThemeMode('dark')).assertFalse();

      expect(migrateLegacyAppearanceMode('graphite')).assertEqual('dark');
      expect(migrateLegacyAppearanceMode('oled')).assertEqual('dark');
      expect(migrateLegacyAppearanceMode('OLED')).assertEqual('dark');
      expect(orbitNormalizeThemeMode('light')).assertEqual('light');
      expect(orbitNormalizeThemeMode('dark')).assertEqual('dark');
      expect(orbitNormalizeThemeMode('system')).assertEqual('system');
      expect(orbitNormalizeThemeMode('corrupted_value')).assertEqual('system');

      expect(resolveOrbitAppearanceIndex('system')).assertEqual(0);
      expect(resolveOrbitAppearanceIndex('light')).assertEqual(1);
      expect(resolveOrbitAppearanceIndex('dark')).assertEqual(2);
      expect(resolveOrbitAppearanceIndex('graphite')).assertEqual(2);
      expect(resolveOrbitAppearanceIndex('oled')).assertEqual(2);
    });

    it('guards setColorMode against synchronous onConfigurationUpdate re-entry and stale system bar colors', 0, () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      store.bindPreferencesBackendForTest(new InMemoryPr6PrefsBackend());
      const colorModeCalls: ConfigurationConstant.ColorMode[] = [];
      const barColors: string[] = [];

      // Simulate HarmonyOS synchronously invoking onConfigurationUpdate inside setColorMode,
      // and verify both: (1) re-entering orbitApplySystemBarTheme never recurses infinitely, and
      // (2) switching dark -> system on a light OS finishes with light status bar icons.
      let simulatedSystemIsDark = false;
      orbitBindThemeHandlersForTest(
        (mode: ConfigurationConstant.ColorMode): void => {
          colorModeCalls.push(mode);
          const resolvedDark = mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
            ? true
            : (mode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT ? false : simulatedSystemIsDark);
          store.setSystemDark(resolvedDark);
          // Even if a re-entrant callback calls orbitApplySystemBarTheme, it must not recurse.
          orbitApplySystemBarTheme(store.palette.isDark);
        },
        (props: window.SystemBarProperties): Promise<void> => {
          barColors.push(props.statusBarContentColor ?? '');
          return Promise.resolve();
        }
      );

      try {
        // Cold start in system mode on light OS
        store.applyPersistedThemeMode();
        expect(colorModeCalls.length).assertEqual(1);
        expect(colorModeCalls[0]).assertEqual(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
        expect(store.palette.isDark).assertFalse();
        expect(barColors[barColors.length - 1]).assertEqual(LIGHT_PALETTE.statusBarContentHex);

        // Window bar sync alone never re-invokes setColorMode
        orbitApplyWindowSystemBars(store.palette.isDark);
        expect(colorModeCalls.length).assertEqual(1);

        // Explicit dark mode dispatches COLOR_MODE_DARK once
        store.setThemeMode('dark');
        expect(colorModeCalls.length).assertEqual(2);
        expect(colorModeCalls[1]).assertEqual(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
        expect(store.palette.isDark).assertTrue();
        expect(barColors[barColors.length - 1]).assertEqual(DARK_PALETTE.statusBarContentHex);

        // Redundant same-mode call skips duplicate setColorMode
        expect(orbitApplyAppColorMode()).assertFalse();
        expect(colorModeCalls.length).assertEqual(2);

        // Switching dark -> system on a light OS must resolve back to light bars (no stale dark overwrite)
        simulatedSystemIsDark = false;
        store.setThemeMode('system');
        expect(colorModeCalls.length).assertEqual(3);
        expect(colorModeCalls[2]).assertEqual(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
        expect(store.palette.isDark).assertFalse();
        expect(barColors[barColors.length - 1]).assertEqual(LIGHT_PALETTE.statusBarContentHex);

        // Throwing setColorMode does not lock out retries
        let shouldThrow = true;
        orbitBindThemeHandlersForTest(
          (mode: ConfigurationConstant.ColorMode): void => {
            colorModeCalls.push(mode);
            if (shouldThrow) {
              throw new Error('transient setColorMode error');
            }
          },
          null
        );
        orbitSetThemeModePreference('light');
        expect(orbitApplyAppColorMode()).assertFalse();
        shouldThrow = false;
        expect(orbitApplyAppColorMode()).assertTrue();
      } finally {
        orbitBindThemeHandlersForTest(null, null);
      }
    });

    it('supports trilingual EN / zh_CN / ja_JP settings search with empty-state and host filtering', 0, () => {
      // English
      const enUsage = searchOrbitSettings('quotas');
      expect(enUsage.length > 0).assertTrue();
      expect(enUsage[0].entry.destination).assertEqual('usage_quotas');

      const enPair = searchOrbitSettings('pairing qr');
      expect(enPair.length > 0).assertTrue();
      expect(
        enPair.some((h: OrbitSettingsSearchHit): boolean =>
          h.entry.destination === 'hosts' ||
          h.entry.destination === 'host_detail' ||
          h.entry.destination === 'pair_host'
        )
      ).assertTrue();

      // Simplified Chinese
      const zhModels = searchOrbitSettings('代理与模型');
      expect(zhModels.length > 0).assertTrue();
      expect(zhModels[0].entry.destination).assertEqual('agents_models');

      const zhLang = searchOrbitSettings('语言');
      expect(zhLang.length > 0).assertTrue();
      expect(zhLang[0].entry.destination).assertEqual('general');

      // Japanese
      const jaUsage = searchOrbitSettings('クォータ');
      expect(jaUsage.length > 0).assertTrue();
      expect(jaUsage[0].entry.destination).assertEqual('usage_quotas');

      // Empty & no match
      expect(searchOrbitSettings('').length).assertEqual(0);
      expect(searchOrbitSettings('   ').length).assertEqual(0);
      expect(searchOrbitSettings('xyz_nonexistent_setting_999').length).assertEqual(0);

      // Host-only filtering when no host is paired
      const noHostFiltered = searchOrbitSettings('quotas', false, false);
      expect(noHostFiltered.length).assertEqual(0);
      const noHostPrefs = searchOrbitSettings('appearance', false, false);
      expect(noHostPrefs.length > 0).assertTrue();
    });

    it('blocks cross-host, ABA, scope-change, and post-unmount late replies via OrbitSettingsRequestGuard', 0, async () => {
      const guard = new OrbitSettingsRequestGuard();
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);

      const d1 = createDeferredString();
      const d2 = createDeferredString();
      bridge.usageDeferredByHost.set('h1', d1);
      bridge.usageDeferredByHost.set('h2', d2);

      let renderedHost = '';
      let renderedCost = -1;
      let toastCount = 0;

      // Launch h1 request
      const tok1 = guard.begin('h1', 'usage_7');
      const p1 = store.getUsageInsightsScoped('h1', 7).then((res: OrbitScopedActionOutcome<UsageInsightsSnapshotDto>) => {
        if (!guard.isCurrent(tok1)) {
          return;
        }
        if (res.ok && res.data !== null) {
          renderedHost = 'h1';
          renderedCost = res.data.total_cost_usd;
          toastCount += 1;
        }
      });

      // Switch to h2 BEFORE h1 replies
      const tok2 = guard.begin('h2', 'usage_7');
      const p2 = store.getUsageInsightsScoped('h2', 7).then((res: OrbitScopedActionOutcome<UsageInsightsSnapshotDto>) => {
        if (!guard.isCurrent(tok2)) {
          return;
        }
        if (res.ok && res.data !== null) {
          renderedHost = 'h2';
          renderedCost = res.data.total_cost_usd;
          toastCount += 1;
        }
      });

      // h2 settles first
      d2.resolve('{"days":7,"total_cost_usd":9.99,"total_cache_savings_usd":0,"total_input_tokens":1,"total_output_tokens":1,"total_cache_read_tokens":0,"total_turns":1,"daily":[],"by_model":[],"by_project":[],"forecasts":[]}');
      await p2;
      expect(renderedHost).assertEqual('h2');
      expect(renderedCost).assertEqual(9.99);
      expect(toastCount).assertEqual(1);

      // Late h1 reply arrives after switch -> MUST be ignored!
      d1.resolve('{"days":7,"total_cost_usd":1.11,"total_cache_savings_usd":0,"total_input_tokens":1,"total_output_tokens":1,"total_cache_read_tokens":0,"total_turns":1,"daily":[],"by_model":[],"by_project":[],"forecasts":[]}');
      await p1;
      expect(renderedHost).assertEqual('h2');
      expect(renderedCost).assertEqual(9.99);
      expect(toastCount).assertEqual(1);

      // ABA switch: h2 -> h1 -> h2 invalidates prior h2 token
      const tokA = guard.begin('h2', 'usage_7');
      guard.invalidate('h1', 'usage_7');
      guard.invalidate('h2', 'usage_7');
      expect(guard.isCurrent(tokA)).assertFalse();

      // Unmount invalidates live token immediately
      const tokLive = guard.begin('h2', 'usage_30');
      expect(guard.isCurrent(tokLive)).assertTrue();
      guard.unmount();
      expect(guard.isCurrent(tokLive)).assertFalse();
    });

    it('manages unified auto-revalidation focus cooldown, bounded polling, background pause, and scope generation', 0, async () => {
      // 1. TTL helper handles unset, zero-TTL, inside-TTL, and expired-TTL windows
      expect(shouldRunWithTtl(undefined, 10_000, 50_000)).assertTrue();
      expect(shouldRunWithTtl(null, 10_000, 50_000)).assertTrue();
      expect(shouldRunWithTtl(45_000, 0, 45_000)).assertTrue();
      expect(shouldRunWithTtl(45_000, 10_000, 54_999)).assertFalse();
      expect(shouldRunWithTtl(45_000, 10_000, 55_000)).assertTrue();

      // 2. Resume bus notifies foreground/background safely and unsubscribes cleanly
      const bus = createOrbitAppResumeBus();
      let fgCount = 0;
      let bgCount = 0;
      const unsub = bus.subscribeLifecycle({
        onForeground: (): void => {
          fgCount += 1;
        },
        onBackground: (): void => {
          bgCount += 1;
        }
      });
      expect(bus.listenerCount()).assertEqual(1);
      bus.notifyBackground();
      expect(bus.isInBackground()).assertTrue();
      expect(bgCount).assertEqual(1);
      bus.notifyForeground();
      expect(bus.isInBackground()).assertFalse();
      expect(fgCount).assertEqual(1);
      unsub();
      expect(bus.listenerCount()).assertEqual(0);

      // 3. Auto-revalidate controller: visibility focus, cooldown, polling + cap, background pause, scope guard, dispose
      const timer = new AutoRevalidateFakeTimer();
      const reasons: OrbitAutoRevalidateReason[] = [];

      const ctrl = createOrbitAutoRevalidateController(
        {
          scopeKey: 'h1',
          focusCooldownMs: 10_000,
          pollIntervalMs: 5_000,
          maxPollTicks: 2,
          shouldSkip: (): boolean => timer.skipFlag,
          onRevalidate: async (reason: OrbitAutoRevalidateReason): Promise<void> => {
            reasons.push(reason);
            if (timer.throwOnce) {
              timer.throwOnce = false;
              throw new Error('simulated transient rpc failure');
            }
            if (timer.deferredRun !== null) {
              const d = timer.deferredRun;
              timer.deferredRun = null;
              await d.promise;
            }
          }
        },
        {
          resumeBus: bus,
          now: (): number => timer.fakeNow,
          setIntervalFn: (cb: () => void, _ms: number): number => {
            const id = timer.nextTimerId++;
            timer.activeTimerId = id;
            timer.intervalCb = cb;
            return id;
          },
          clearIntervalFn: (timerId: number): void => {
            timer.clearCount += 1;
            if (timer.activeTimerId === timerId) {
              timer.activeTimerId = null;
              timer.intervalCb = null;
            }
          }
        }
      );

      // Becomes visible -> immediate focus revalidation and starts poll interval
      ctrl.setVisible(true);
      await Promise.resolve();
      expect(reasons.length).assertEqual(1);
      expect(reasons[0]).assertEqual('focus');
      expect(timer.activeTimerId !== null).assertTrue();

      // Foreground resume within focus cooldown skips focus trigger; poll still runs up to maxPollTicks
      timer.fakeNow += 2_000;
      bus.notifyForeground();
      await Promise.resolve();
      expect(reasons.length).assertEqual(1);

      expect(timer.intervalCb !== null).assertTrue();
      timer.tick();
      await Promise.resolve();
      expect(reasons.length).assertEqual(2);
      expect(reasons[1]).assertEqual('poll');

      timer.tick();
      await Promise.resolve();
      expect(reasons.length).assertEqual(3);

      // Third tick hits maxPollTicks=2 and stops timer automatically
      timer.tick();
      await Promise.resolve();
      expect(reasons.length).assertEqual(3);
      expect(timer.activeTimerId).assertNull();

      // After cooldown expires, foreground resume fires focus and restarts bounded polling
      timer.fakeNow += 15_000;
      bus.notifyForeground();
      await Promise.resolve();
      expect(reasons.length).assertEqual(4);
      expect(reasons[3]).assertEqual('focus');
      expect(timer.activeTimerId !== null).assertTrue();

      // App entering background stops polling and suppresses foreground-gated triggers
      bus.notifyBackground();
      expect(timer.activeTimerId).assertNull();
      await ctrl.trigger('poll');
      expect(reasons.length).assertEqual(4);

      // Rejection inside onRevalidate MUST clear inFlight safely
      bus.notifyForeground();
      await Promise.resolve();
      timer.fakeNow += 15_000;
      timer.throwOnce = true;
      await ctrl.trigger('poll');
      expect(ctrl.inFlight).assertFalse();

      // shouldSkip blocks triggers while active (e.g. create/edit form open)
      timer.skipFlag = true;
      const beforeSkipLen = reasons.length;
      await ctrl.trigger('poll');
      expect(reasons.length).assertEqual(beforeSkipLen);
      timer.skipFlag = false;

      // In-flight de-duplication & scope change generation guard: late settle on old scope does NOT cool new scope
      const hold = createDeferredString();
      timer.deferredRun = hold;
      const inflightCountBefore = reasons.length;
      const pendingOld = ctrl.trigger('poll');
      expect(ctrl.inFlight).assertTrue();
      await ctrl.trigger('poll'); // deduplicated while inFlight=true
      expect(reasons.length).assertEqual(inflightCountBefore + 1);
      const holdNew = createDeferredString();
      timer.deferredRun = holdNew;
      ctrl.update({ scopeKey: 'h2' });
      expect(reasons.length).assertEqual(inflightCountBefore + 2);
      expect(reasons[reasons.length - 1]).assertEqual('focus');
      hold.resolve('done');
      await pendingOld;
      expect(ctrl.inFlight).assertTrue();
      await ctrl.trigger('poll');
      expect(reasons.length).assertEqual(inflightCountBefore + 2);
      holdNew.resolve('done');
      await holdNew.promise;
      await Promise.resolve();
      expect(ctrl.inFlight).assertFalse();
      ctrl.markFresh();
      ctrl.dispose();
      expect(timer.clearCount > 0).assertTrue();
      expect(bus.listenerCount()).assertEqual(0);
      expect(ctrl.isVisible).assertFalse();
    });

    it('maps four-tier native haptics accurately and falls back to 10ms time vibration on unsupported or errors', 0, async () => {
      // Exact SDK preset IDs
      expect(resolveNativeHapticEffectId('selection')).assertEqual('haptic.effect.soft');
      expect(resolveNativeHapticEffectId('action')).assertEqual('haptic.effect.soft');
      expect(resolveNativeHapticEffectId('success')).assertEqual('haptic.notice.success');
      expect(resolveNativeHapticEffectId('warning')).assertEqual('haptic.notice.warning');

      // Backward-compatible numeric normalization
      expect(normalizeOrbitHapticPreset(6)).assertEqual('selection');
      expect(normalizeOrbitHapticPreset(10)).assertEqual('action');
      expect(normalizeOrbitHapticPreset(14)).assertEqual('success');
      expect(normalizeOrbitHapticPreset(18)).assertEqual('warning');

      // 1. Supported presets fire preset vibration without fallback
      const presetCalls: string[] = [];
      const timeCalls: number[] = [];
      const okDriver: OrbitNativeHapticDriver = {
        isAvailable: (): boolean => true,
        isSupportEffectSync: (_id: string): boolean => true,
        startPresetVibration: async (id: string): Promise<void> => {
          presetCalls.push(id);
        },
        startTimeVibration: async (ms: number): Promise<void> => {
          timeCalls.push(ms);
        }
      };
      const allPresets: OrbitHapticPreset[] = ['selection', 'action', 'success', 'warning'];
      for (let i = 0; i < allPresets.length; i++) {
        triggerNativeHapticWithDriver(allPresets[i], okDriver);
      }
      expect(presetCalls.length).assertEqual(4);
      expect(presetCalls[0]).assertEqual('haptic.effect.soft');
      expect(presetCalls[1]).assertEqual('haptic.effect.soft');
      expect(presetCalls[2]).assertEqual('haptic.notice.success');
      expect(presetCalls[3]).assertEqual('haptic.notice.warning');
      expect(timeCalls.length).assertEqual(0);

      // 2. Unsupported preset falls back to 10ms time vibration
      const unsupportedTimes: number[] = [];
      const unsupportedDriver: OrbitNativeHapticDriver = {
        isAvailable: (): boolean => true,
        isSupportEffectSync: (_id: string): boolean => false,
        startPresetVibration: async (_id: string): Promise<void> => {},
        startTimeVibration: async (ms: number): Promise<void> => {
          unsupportedTimes.push(ms);
        }
      };
      triggerNativeHapticWithDriver('success', unsupportedDriver);
      expect(unsupportedTimes.length).assertEqual(1);
      expect(unsupportedTimes[0]).assertEqual(10);

      // 3. Probe throwing synchronously falls back to 10ms time vibration
      const throwProbeTimes: number[] = [];
      const throwProbeDriver: OrbitNativeHapticDriver = {
        isAvailable: (): boolean => true,
        isSupportEffectSync: (_id: string): boolean => {
          throw new Error('sensor error');
        },
        startPresetVibration: async (_id: string): Promise<void> => {},
        startTimeVibration: async (ms: number): Promise<void> => {
          throwProbeTimes.push(ms);
        }
      };
      triggerNativeHapticWithDriver('warning', throwProbeDriver);
      expect(throwProbeTimes.length).assertEqual(1);
      expect(throwProbeTimes[0]).assertEqual(10);

      // 4. Async preset rejection falls back to 10ms time vibration
      const rejectTimes: number[] = [];
      const rejectDriver: OrbitNativeHapticDriver = {
        isAvailable: (): boolean => true,
        isSupportEffectSync: (_id: string): boolean => true,
        startPresetVibration: async (_id: string): Promise<void> => {
          throw new Error('preset failed');
        },
        startTimeVibration: async (ms: number): Promise<void> => {
          rejectTimes.push(ms);
        }
      };
      triggerNativeHapticWithDriver('action', rejectDriver);
      await Promise.resolve();
      await Promise.resolve();
      expect(rejectTimes.length).assertEqual(1);
      expect(rejectTimes[0]).assertEqual(10);
    });

    it('zeros animation durations under reducedMotion and normalizes language and send behavior', 0, () => {
      expect(OrbitTheme.resolveDuration(180, true)).assertEqual(0);
      expect(OrbitTheme.resolveDuration(180, false)).assertEqual(180);
      expect(OrbitTheme.resolveMotion(OrbitTheme.MOTION_UI, true).duration).assertEqual(0);
      expect(OrbitTheme.resolveMotion(OrbitTheme.MOTION_UI, false).duration).assertEqual(OrbitTokens.DUR_UI);

      expect(normalizeOrbitAppLanguage('en')).assertEqual('en');
      expect(normalizeOrbitAppLanguage('zh_CN')).assertEqual('zh_CN');
      expect(normalizeOrbitAppLanguage('ja_JP')).assertEqual('ja_JP');
      expect(normalizeOrbitAppLanguage('zh-Hans')).assertEqual('zh_CN');
      expect(normalizeOrbitAppLanguage('ja-JP')).assertEqual('ja_JP');
      expect(normalizeOrbitAppLanguage('unknown')).assertEqual('system');

      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      expect(store.activeTurnSendBehavior).assertEqual('queue');
      store.setActiveTurnSendBehavior('steer');
      expect(store.activeTurnSendBehavior).assertEqual('steer');
      store.setActiveTurnSendBehavior('interrupt');
      expect(store.activeTurnSendBehavior).assertEqual('queue');
      store.setActiveTurnSendBehavior('bogus');
      expect(store.activeTurnSendBehavior).assertEqual('queue');
    });

    it('preserves literal trailing-space cwd across MCP, Skills, and Memory scoped RPCs (P0)', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      const trailingCwd = '/repo/project ';

      await store.listExternalMcpServersScoped('h1', trailingCwd);
      await store.toggleExternalMcpServerScoped('h1', 'orbit_user:fs', false, trailingCwd);
      await store.listManagedSkillsScoped('h1', trailingCwd);
      await store.listProjectMemoriesScoped('h1', trailingCwd, 50);
      await store.confirmProjectMemoryScoped('h1', 'mem-space', trailingCwd);
      await store.deleteProjectMemoryScoped('h1', 'mem-space', trailingCwd);

      expect(bridge.listMcpCalls[0]).assertEqual(`h1|${trailingCwd}`);
      expect(bridge.toggleMcpCalls[0]).assertEqual(`h1|orbit_user:fs|0|${trailingCwd}`);
      expect(bridge.listSkillsCalls[0]).assertEqual(`h1|${trailingCwd}`);
      expect(bridge.listMemoriesCalls[0]).assertEqual(`h1|${trailingCwd}|50`);
      expect(bridge.confirmMemoryCalls[0]).assertEqual(`h1|mem-space|${trailingCwd}`);
      expect(bridge.deleteMemoryCalls[0]).assertEqual(`h1|mem-space|${trailingCwd}`);
    });

    it('blocks stale Memory delete confirmations and global hostSelectionEpoch ABA switches (P1-1 & P1-2)', 0, async () => {
      const guard = new OrbitSettingsRequestGuard();
      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"},{"host_id":"h2","display_name":"Host 2","status":"connected"}],"projects":[],"total_pending_approvals":0}';
      const store = createPr6TestStore(bridge);
      store.selectHost('h1');
      const epoch1 = store.hostSelectionEpoch;

      // Freeze delete confirmation on h1
      const snap = guard.freezeDeleteConfirm('h1', 'memory::/repo ', '/repo ', 'item', epoch1, 1);
      expect(guard.isDeleteConfirmValid(snap, 'h1', 'memory::/repo ', '/repo ', epoch1, 1)).assertTrue();

      // Switch global host h1 -> h2 and back h2 -> h1 (ABA)
      store.selectHost('h2');
      const epoch2 = store.hostSelectionEpoch;
      expect(epoch2 > epoch1).assertTrue();
      expect(guard.isDeleteConfirmValid(snap, 'h1', 'memory::/repo ', '/repo ', epoch2, 1)).assertFalse();

      store.selectHost('h1');
      const epoch3 = store.hostSelectionEpoch;
      expect(epoch3 > epoch2).assertTrue();
      expect(guard.isDeleteConfirmValid(snap, 'h1', 'memory::/repo ', '/repo ', epoch3, 1)).assertFalse();

      // New snapshot invalidated by cwd change, cancel, hide, and unmount
      const snap2 = guard.freezeDeleteConfirm('h1', 'memory::/repo', '/repo', 'item', epoch3, 2);
      expect(guard.isDeleteConfirmValid(snap2, 'h1', 'memory::/repo ', '/repo ', epoch3, 2)).assertFalse();
      guard.cancelDeleteConfirm();
      expect(guard.isDeleteConfirmValid(snap2, 'h1', 'memory::/repo', '/repo', epoch3, 2)).assertFalse();

      const snap3 = guard.freezeDeleteConfirm('h1', 'memory::/repo', '/repo', 'item', epoch3, 2);
      guard.setVisible(false);
      expect(guard.isDeleteConfirmValid(snap3, 'h1', 'memory::/repo', '/repo', epoch3, 2)).assertFalse();

      // Test Push scoped helper returns structured outcome without polluting global toast
      store.toastMessage = '';
      store.toastResource = null;
      const pushOk = await store.sendTestPushNotificationScoped('h1');
      expect(pushOk.ok).assertTrue();
      expect(bridge.testPushCalls.length).assertEqual(1);
      expect(store.toastMessage).assertEqual('');
      expect(store.toastResource === null).assertTrue();

      // copyToClipboard uses localized $r('app.string.*') resource rather than bare English toastMessage
      store.copyToClipboard('orbit://pair/demo-token');
      expect(store.toastResource !== null).assertTrue();

      // Host-scoped extension cwd NEVER leaks h1's activeCwd when targeting h2
      expect(
        resolveHostScopedExtensionCwdPure('h2', 'h1', '/host1-only', [], true, '')
      ).assertEqual(null);
      expect(
        resolveHostScopedExtensionCwdPure('h2', 'h1', '/host1-only', ['/host2-repo '], true, '')
      ).assertEqual('/host2-repo ');
      expect(
        resolveHostScopedExtensionCwdPure('h1', 'h1', '/host1-only ', ['/host1-only '], true, '')
      ).assertEqual('/host1-only ');
    });

    it('isolates same-page concurrent row writes so settling B never orphans A (P1-3)', 0, () => {
      const guard = new OrbitSettingsRequestGuard();
      const loadTok = guard.beginLoad('h1', 'mcp::/repo', 1, 1);
      const tokA = guard.beginItemWrite('h1', 'mcp::/repo', 'server-A', 1, 1);
      const tokB = guard.beginItemWrite('h1', 'mcp::/repo', 'server-B', 1, 1);

      // B completes first; BOTH B and A remain current, and list load remains unaffected
      expect(guard.isItemWriteCurrent(tokB, 1, 1)).assertTrue();
      expect(guard.isItemWriteCurrent(tokA, 1, 1)).assertTrue();
      expect(guard.isCurrent(loadTok, 1, 1)).assertTrue();

      // Switching scope immediately invalidates both A and B
      guard.beginLoad('h1', 'mcp::/other', 1, 1);
      expect(guard.isItemWriteCurrent(tokA, 1, 1)).assertFalse();
      expect(guard.isItemWriteCurrent(tokB, 1, 1)).assertFalse();
    });

    it('matches all rendered trilingual UI titles, direct host_detail search, and system locale display (P1-4 & P1-7)', 0, () => {
      const zhTargets: Array<[string, string]> = [
        ['主机管理', 'hosts'],
        ['默认权限模式', 'general'],
        ['代理与模型', 'agents_models'],
        ['用量与配额', 'usage_quotas']
      ];
      for (let i = 0; i < zhTargets.length; i++) {
        const hits = searchOrbitSettings(zhTargets[i][0]);
        expect(hits.length > 0).assertTrue();
        expect(hits[0].entry.destination).assertEqual(zhTargets[i][1]);
      }

      const jaTargets: Array<[string, string]> = [
        ['デフォルト権限モード', 'general'],
        ['エージェントとモデル', 'agents_models'],
        ['使用量とクォータ', 'usage_quotas']
      ];
      for (let i = 0; i < jaTargets.length; i++) {
        const hits = searchOrbitSettings(jaTargets[i][0]);
        expect(hits.length > 0).assertTrue();
        expect(hits[0].entry.destination).assertEqual(jaTargets[i][1]);
      }

      // Direct host_detail search destination
      const detailHits = searchOrbitSettings('host detail');
      expect(detailHits.length > 0).assertTrue();
      expect(detailHits[0].entry.destination).assertEqual('host_detail');
      const zhDetailHits = searchOrbitSettings('主机详情');
      expect(zhDetailHits.length > 0).assertTrue();
      expect(zhDetailHits[0].entry.destination).assertEqual('host_detail');

      // System language preference resolves effective locale instead of defaulting to English
      expect(resolveEffectiveOrbitLanguage('system', 'zh-Hans')).assertEqual('zh_CN');
      expect(resolveEffectiveOrbitLanguage('system', 'ja-JP')).assertEqual('ja_JP');
      expect(resolveEffectiveOrbitLanguage('system', 'en-US')).assertEqual('en');
      const hostsEntry = searchOrbitSettings('hosts')[0].entry;
      expect(localizeSettingsSearchTitle(hostsEntry, 'system', 'zh-Hans')).assertEqual('主机管理');
      expect(localizeSettingsSearchGroup(hostsEntry, 'system', 'ja-JP')).assertEqual('フリートと同期');

      // Default Model and Effort setters update store selection (P1-7)
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      store.setComposerModel('gpt-5.4');
      expect(store.composerModel).assertEqual('gpt-5.4');
      store.setComposerEffort('high');
      expect(store.composerEffort).assertEqual('high');
    });

    it('persists host-scoped default provider, model, and effort across cold store rebuild without touching active agents (R2-P1-3 & R2-P1-4)', 0, () => {
      // Shared disk-backed Preferences simulation across Store instances
      const prefsBackend = new InMemoryPr6PrefsBackend();
      prefsBackend.backing.set(
        'orbit.harmony.v2.draft_prefs',
        'provider=codex\nmodel=m1\neffort=low\npermissionMode=local\nsidebarProjectSort=recent\nsidebarThreadFilter=all'
      );

      const h1Detail = '{"host":{"host_id":"h1","display_name":"Host 1","status":"connected","available_providers":["codex","claude_code"]},"agents":[],"provider_catalogs":[{"provider":"codex","models":[{"id":"m1","label":"M1","description":"","is_default":true,"default_effort":"low","thinking_options":[{"effort":"low","label":"Low","is_default":true},{"effort":"high","label":"High","is_default":false}]},{"id":"m2","label":"M2","description":"","is_default":false,"default_effort":"high","thinking_options":[{"effort":"low","label":"Low","is_default":false},{"effort":"high","label":"High","is_default":true}]}],"configured_default_model":"m1","configured_default_effort":"low"}],"quotas":[],"discovered_projects":[],"workspaces":[]}';
      const h2Detail = '{"host":{"host_id":"h2","display_name":"Host 2","status":"connected","available_providers":["claude_code"]},"agents":[],"provider_catalogs":[{"provider":"claude_code","models":[{"id":"claude-sonnet-4-6","label":"Sonnet","description":"","is_default":true,"default_effort":"medium","thinking_options":[{"effort":"medium","label":"Medium","is_default":true},{"effort":"high","label":"High","is_default":false}]}],"configured_default_model":"claude-sonnet-4-6","configured_default_effort":"medium"}],"quotas":[],"discovered_projects":[],"workspaces":[]}';
      const fleet = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"},{"host_id":"h2","display_name":"Host 2","status":"connected"}],"projects":[],"total_pending_approvals":0}';

      // 1. Store #1 restores m1/low from pre-seeded preferences in new-session draft mode
      const bridge1 = new FakePr6CoreBridge();
      bridge1.fleetJson = fleet;
      bridge1.hostDetailByHost.set('h1', h1Detail);
      bridge1.hostDetailByHost.set('h2', h2Detail);
      const store1 = new OrbitHarmonyStore();
      store1.bindPreferencesBackendForTest(prefsBackend);
      store1.initializeWithTestBridge(bridge1);
      store1.selectHost('h1');
      store1.isNewSessionDraft = true;
      store1.selectedAgentId = '';
      expect(store1.composerProvider).assertEqual('codex');
      expect(store1.composerModel).assertEqual('m1');
      expect(store1.composerEffort).assertEqual('low');

      // 2. Select m2 & high via host-scoped Settings defaults -> MUST write & flush Preferences
      const putsBefore = prefsBackend.putCount;
      const flushesBefore = prefsBackend.flushCount;
      store1.setHostDefaultModel('h1', 'm2');
      store1.setHostDefaultEffort('h1', 'high');
      expect(store1.composerModel).assertEqual('m2');
      expect(store1.composerEffort).assertEqual('high');
      expect(prefsBackend.putCount > putsBefore).assertTrue();
      expect(prefsBackend.flushCount > flushesBefore).assertTrue();

      // 3. Cold-start Store #2 from the SAME backing store -> MUST restore m2/high!
      const bridge2 = new FakePr6CoreBridge();
      bridge2.fleetJson = fleet;
      bridge2.hostDetailByHost.set('h1', h1Detail);
      bridge2.hostDetailByHost.set('h2', h2Detail);
      const store2 = new OrbitHarmonyStore();
      store2.bindPreferencesBackendForTest(prefsBackend);
      store2.initializeWithTestBridge(bridge2);
      store2.selectHost('h1');
      expect(store2.getHostDefaultModel('h1')).assertEqual('m2');
      expect(store2.getHostDefaultEffort('h1')).assertEqual('high');
      expect(store2.composerModel).assertEqual('m2');
      expect(store2.composerEffort).assertEqual('high');

      // 4. R2-P1-4: With h1 running `agent-from-h1`, setting defaults on h2 MUST emit 0 switchAgentProvider / setAgentConfig RPCs!
      store2.isNewSessionDraft = false;
      store2.selectedAgentId = 'agent-from-h1';
      store2.composerProvider = 'codex';
      store2.composerModel = 'm2';
      store2.composerEffort = 'high';
      store2.setHostDefaultProvider('h2', 'claude_code');
      store2.setHostDefaultModel('h2', 'claude-sonnet-4-6');
      store2.setHostDefaultEffort('h2', 'high');

      expect(bridge2.switchAgentProviderCalls.length).assertEqual(0);
      expect(bridge2.setAgentConfigCalls.length).assertEqual(0);
      expect(store2.composerProvider).assertEqual('codex');
      expect(store2.composerModel).assertEqual('m2');
      expect(store2.composerEffort).assertEqual('high');
      expect(store2.getHostDefaultProvider('h2')).assertEqual('claude_code');
      expect(store2.getHostDefaultModel('h2')).assertEqual('claude-sonnet-4-6');
      expect(store2.getHostDefaultEffort('h2')).assertEqual('high');

      // Even changing h1 defaults while h1 has a running agent MUST NOT call switchAgentProvider on the live agent
      store2.setHostDefaultProvider('h1', 'claude_code');
      expect(bridge2.switchAgentProviderCalls.length).assertEqual(0);
      expect(store2.composerProvider).assertEqual('codex');
      expect(store2.getHostDefaultProvider('h1')).assertEqual('claude_code');
    });

    it('rejects stale workspace delete confirms on live cwd mismatch and supports hide->show reload recovery (R2-P0-1 & R2-P1-2)', 0, () => {
      const guard = new OrbitSettingsRequestGuard();
      const load1 = guard.beginLoad('h1', 'h1\u0000/east', 1, 1);
      expect(guard.isCurrent(load1, 1, 1)).assertTrue();

      // Freeze delete confirm on east; switching live cwd to west MUST reject even if host matches
      const snap = guard.freezeDeleteConfirm('h1', 'h1\u0000/east', '/east', 'same', 1, 1);
      expect(guard.isDeleteConfirmValid(snap, 'h1', 'h1\u0000/east', '/east', 1, 1)).assertTrue();
      expect(guard.isDeleteConfirmValid(snap, 'h1', 'h1\u0000/west', '/west', 1, 1)).assertFalse();

      // Hide invalidates in-flight load; re-showing and launching fresh load succeeds cleanly
      const inflight = guard.beginLoad('h1', 'h1\u0000/west', 1, 1);
      guard.setVisible(false);
      expect(guard.isVisible).assertFalse();
      expect(guard.isCurrent(inflight, 1, 1)).assertFalse();
      guard.setVisible(true);
      expect(guard.isVisible).assertTrue();
      const reloaded = guard.beginLoad('h1', 'h1\u0000/west', 1, 1);
      expect(guard.isCurrent(reloaded, 1, 1)).assertTrue();
    });

    it('enforces immutable load-batch Memory row bindings for POSIX backslash and symlink workspaces plus host-scoped Provider defaults (R4-P0-1, R4-P1-1 & R3-P1-3)', 0, () => {
      const makeMem = (id: string, workspaceRoot: string, title: string): ProjectMemoryItemDto => ({
        id: id,
        workspace_root: workspaceRoot,
        title: title,
        content: 'body',
        category: 'convention',
        status: 'hypothesis',
        confidence: 0.9,
        file_paths: [],
        tags: [],
        source_provider: 'claude',
        source_agent_id: 'ag-1',
        source_path: null,
        access_count: 1,
        created_at_ms: 1,
        updated_at_ms: 1,
        last_accessed_ms: 1
      });

      // R4-P0-1: POSIX `east\` (U+005C) and `east` are strictly distinct workspaces.
      // A stale row binding captured from `east\` (`loadSeq = 1`) MUST be rejected once `east` (`loadSeq = 2`) loads,
      // even when both workspaces contain the exact same item ID (`stale`).
      const eastBackslashCwd = '/tmp/work/east\\';
      const eastPlainCwd = '/tmp/work/east';
      const eastBackslashBinding: OrbitMemoryRowBinding = {
        loadSeq: 1,
        hostId: 'h1',
        hostSelectionEpoch: 3,
        rootEpoch: 1,
        visibleEpoch: 2,
        scopeKey: `h1\u0000${eastBackslashCwd}`,
        requestCwd: eastBackslashCwd,
        item: makeMem('stale', eastBackslashCwd, 'Backslash Title')
      };
      const eastPlainBinding: OrbitMemoryRowBinding = {
        loadSeq: 2,
        hostId: 'h1',
        hostSelectionEpoch: 3,
        rootEpoch: 1,
        visibleEpoch: 2,
        scopeKey: `h1\u0000${eastPlainCwd}`,
        requestCwd: eastPlainCwd,
        item: makeMem('stale', eastPlainCwd, 'Plain East Title')
      };

      // Active while `east\` batch 1 is live
      expect(
        isMemoryRowBindingActive(
          eastBackslashBinding,
          true,
          true,
          2,
          1,
          'h1',
          3,
          1,
          `h1\u0000${eastBackslashCwd}`,
          eastBackslashCwd,
          [eastBackslashBinding]
        )
      ).assertTrue();

      // Immediately rejected during cross-scope transition (`loadedListSeq = 0`, cleared list)
      expect(
        isMemoryRowBindingActive(
          eastBackslashBinding,
          true,
          true,
          2,
          0,
          'h1',
          3,
          1,
          `h1\u0000${eastPlainCwd}`,
          eastPlainCwd,
          []
        )
      ).assertFalse();

      // Still rejected after `east` batch 2 finishes loading (0 dialog, 0 RPC!)
      expect(
        isMemoryRowBindingActive(
          eastBackslashBinding,
          true,
          true,
          2,
          2,
          'h1',
          3,
          1,
          `h1\u0000${eastPlainCwd}`,
          eastPlainCwd,
          [eastPlainBinding]
        )
      ).assertFalse();
      expect(
        isMemoryRowBindingActive(
          eastPlainBinding,
          true,
          true,
          2,
          2,
          'h1',
          3,
          1,
          `h1\u0000${eastPlainCwd}`,
          eastPlainCwd,
          [eastPlainBinding]
        )
      ).assertTrue();

      // R4-P1-1: macOS symlink alias `/tmp/demo/east/` where daemon returns canonical `/private/tmp/demo/east`
      // MUST remain actionable with zero client path string guessing and preserve verbatim `requestCwd`.
      const symlinkRequestCwd = '/tmp/demo/east/';
      const symlinkBinding: OrbitMemoryRowBinding = {
        loadSeq: 3,
        hostId: 'h1',
        hostSelectionEpoch: 3,
        rootEpoch: 1,
        visibleEpoch: 2,
        scopeKey: `h1\u0000${symlinkRequestCwd}`,
        requestCwd: symlinkRequestCwd,
        item: makeMem('sym-1', '/private/tmp/demo/east', 'Symlink Memory')
      };
      expect(
        isMemoryRowBindingActive(
          symlinkBinding,
          true,
          true,
          2,
          3,
          'h1',
          3,
          1,
          `h1\u0000${symlinkRequestCwd}`,
          symlinkRequestCwd,
          [symlinkBinding]
        )
      ).assertTrue();
      expect(symlinkBinding.requestCwd).assertEqual('/tmp/demo/east/');

      // Host epoch bump (ABA) invalidates symlink binding immediately
      expect(
        isMemoryRowBindingActive(
          symlinkBinding,
          true,
          true,
          2,
          3,
          'h1',
          4,
          1,
          `h1\u0000${symlinkRequestCwd}`,
          symlinkRequestCwd,
          [symlinkBinding]
        )
      ).assertFalse();

      // R3-P1-3: selecting Claude on h2 MUST use h2's configured_default_model (`h2-default`), NEVER h1's `only-h1`!
      const prefsBackend = new InMemoryPr6PrefsBackend();
      const fleet = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"},{"host_id":"h2","display_name":"Host 2","status":"connected"}],"projects":[],"total_pending_approvals":0}';
      const h1Detail = '{"host":{"host_id":"h1","display_name":"Host 1","status":"connected","available_providers":["claude_code"]},"agents":[],"provider_catalogs":[{"provider":"claude_code","models":[{"id":"only-h1","label":"Only H1","description":"","is_default":true,"default_effort":"low","thinking_options":[{"effort":"low","label":"Low","is_default":true}]}],"configured_default_model":"only-h1","configured_default_effort":"low"}],"quotas":[],"discovered_projects":[],"workspaces":[]}';
      const h2Detail = '{"host":{"host_id":"h2","display_name":"Host 2","status":"connected","available_providers":["claude_code"]},"agents":[],"provider_catalogs":[{"provider":"claude_code","models":[{"id":"h2-default","label":"H2 Default","description":"","is_default":true,"default_effort":"medium","thinking_options":[{"effort":"medium","label":"Medium","is_default":true},{"effort":"high","label":"High","is_default":false}]},{"id":"h2-alt","label":"H2 Alt","description":"","is_default":false,"default_effort":"high","thinking_options":[{"effort":"high","label":"High","is_default":true}]}],"configured_default_model":"h2-default","configured_default_effort":"medium"}],"quotas":[],"discovered_projects":[],"workspaces":[]}';

      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson = fleet;
      bridge.hostDetailByHost.set('h1', h1Detail);
      bridge.hostDetailByHost.set('h2', h2Detail);
      const store = new OrbitHarmonyStore();
      store.bindPreferencesBackendForTest(prefsBackend);
      store.initializeWithTestBridge(bridge);
      store.selectHost('h1');
      store.reloadHost('h2');
      store.isNewSessionDraft = false;
      store.selectedAgentId = 'agent-from-h1';
      store.composerProvider = 'claude_code';
      store.composerModel = 'only-h1';
      store.composerEffort = 'low';

      // Click Claude Provider on h2 settings page
      store.setHostDefaultProvider('h2', 'claude_code');

      expect(store.getHostDefaultProvider('h2')).assertEqual('claude_code');
      expect(store.getHostDefaultModel('h2')).assertEqual('h2-default');
      expect(store.getHostDefaultEffort('h2')).assertEqual('medium');
      expect(bridge.switchAgentProviderCalls.length).assertEqual(0);
      expect(bridge.setAgentConfigCalls.length).assertEqual(0);
      expect(store.composerModel).assertEqual('only-h1');

      // Persisted JSON on disk for h2 MUST contain h2-default and NEVER only-h1
      const persistedMapRaw = prefsBackend.backing.get('orbit.harmony.v2.host_default_agent_prefs_json') ?? '';
      expect(persistedMapRaw).assertContain('h2-default');
      expect(persistedMapRaw.includes('only-h1')).assertFalse();
    });

    it('settles in-flight Memory confirm and delete across same-scope refresh snapshots while preserving strict pre-dispatch batch checks (R5-P1-1)', 0, () => {
      const makeMem = (id: string, title: string, status: string): ProjectMemoryItemDto => ({
        id: id,
        workspace_root: '/repo/east',
        title: title,
        content: 'body',
        category: 'convention',
        status: status,
        confidence: 0.9,
        file_paths: [],
        tags: [],
        source_provider: 'claude',
        source_agent_id: 'ag-1',
        source_path: null,
        access_count: 1,
        created_at_ms: 1,
        updated_at_ms: 1,
        last_accessed_ms: 1
      });
      const scopeKey = 'h1\u0000/repo/east';
      const guard = new OrbitSettingsRequestGuard();
      guard.beginLoad('h1', scopeKey, 1, 0);

      // Batch 8: initial list [m1(hypothesis), m2(hypothesis)]
      const b8m1: OrbitMemoryRowBinding = {
        loadSeq: 8,
        hostId: 'h1',
        hostSelectionEpoch: 1,
        rootEpoch: 0,
        visibleEpoch: 2,
        scopeKey: scopeKey,
        requestCwd: '/repo/east',
        item: makeMem('m1', 'Mem 1', 'hypothesis')
      };
      const b8m2: OrbitMemoryRowBinding = {
        loadSeq: 8,
        hostId: 'h1',
        hostSelectionEpoch: 1,
        rootEpoch: 0,
        visibleEpoch: 2,
        scopeKey: scopeKey,
        requestCwd: '/repo/east',
        item: makeMem('m2', 'Mem 2', 'hypothesis')
      };

      // 1. Confirm m1 dispatched at loadSeq=8 (held in flight); same-scope refresh arrives FIRST -> loadSeq=9 with stale hypothesis
      const confirmTok = guard.beginItemWrite('h1', scopeKey, 'm1', 1, 0);
      const refreshTok = guard.beginLoad('h1', scopeKey, 1, 0);
      expect(guard.isCurrent(refreshTok, 1, 0)).assertTrue();
      let liveBindings: OrbitMemoryRowBinding[] = [
        {
          loadSeq: 9,
          hostId: 'h1',
          hostSelectionEpoch: 1,
          rootEpoch: 0,
          visibleEpoch: 2,
          scopeKey: scopeKey,
          requestCwd: '/repo/east',
          item: makeMem('m1', 'Mem 1', 'hypothesis')
        },
        {
          loadSeq: 9,
          hostId: 'h1',
          hostSelectionEpoch: 1,
          rootEpoch: 0,
          visibleEpoch: 2,
          scopeKey: scopeKey,
          requestCwd: '/repo/east',
          item: makeMem('m2', 'Mem 2', 'hypothesis')
        }
      ];

      // Pre-dispatch old batch-8 click MUST STILL be rejected once batch-9 is live
      expect(
        isMemoryRowBindingActive(b8m1, true, true, 2, 9, 'h1', 1, 0, scopeKey, '/repo/east', liveBindings)
      ).assertFalse();
      // Yet the ALREADY-DISPATCHED confirm RPC MUST settle cleanly onto batch-9!
      expect(guard.isItemWriteCurrent(confirmTok, 1, 0)).assertTrue();
      expect(
        canSettleMemoryRowWrite(
          b8m1,
          true,
          true,
          2,
          9,
          'h1',
          scopeKey,
          '/repo/east',
          'h1',
          1,
          0,
          scopeKey,
          '/repo/east'
        )
      ).assertTrue();
      liveBindings = applySettledMemoryConfirm(liveBindings, 'm1', 999);
      expect(liveBindings.length).assertEqual(2);
      expect(liveBindings[0].item.status).assertEqual('confirmed');
      expect(liveBindings[0].loadSeq).assertEqual(9);
      expect(liveBindings[1].item.status).assertEqual('hypothesis');

      // 2. Delete m2 dispatched at loadSeq=9 (held in flight); same-scope refresh arrives FIRST -> loadSeq=10 with stale m2 still present
      const delTok = guard.beginItemWrite('h1', scopeKey, 'm2', 1, 0);
      const b9m2 = liveBindings[1];
      guard.beginLoad('h1', scopeKey, 1, 0);
      let liveBindings10: OrbitMemoryRowBinding[] = [
        {
          loadSeq: 10,
          hostId: 'h1',
          hostSelectionEpoch: 1,
          rootEpoch: 0,
          visibleEpoch: 2,
          scopeKey: scopeKey,
          requestCwd: '/repo/east',
          item: makeMem('m1', 'Mem 1', 'confirmed')
        },
        {
          loadSeq: 10,
          hostId: 'h1',
          hostSelectionEpoch: 1,
          rootEpoch: 0,
          visibleEpoch: 2,
          scopeKey: scopeKey,
          requestCwd: '/repo/east',
          item: makeMem('m2', 'Mem 2', 'hypothesis')
        }
      ];
      expect(guard.isItemWriteCurrent(delTok, 1, 0)).assertTrue();
      expect(
        canSettleMemoryRowWrite(
          b9m2,
          true,
          true,
          2,
          10,
          'h1',
          scopeKey,
          '/repo/east',
          'h1',
          1,
          0,
          scopeKey,
          '/repo/east'
        )
      ).assertTrue();
      liveBindings10 = applySettledMemoryDelete(liveBindings10, 'm2');
      expect(liveBindings10.length).assertEqual(1);
      expect(liveBindings10[0].item.id).assertEqual('m1');
      expect(liveBindings10[0].loadSeq).assertEqual(10);

      // 3. ABA cross-workspace switch (east -> west -> east) STILL rejects in-flight write!
      const abaTok = guard.beginItemWrite('h1', scopeKey, 'm1', 1, 0);
      guard.beginLoad('h1', 'h1\u0000/repo/west', 1, 0);
      guard.beginLoad('h1', scopeKey, 1, 0);
      expect(guard.isItemWriteCurrent(abaTok, 1, 0)).assertFalse();

      // 4. Same-scope refresh settlement parity for MCP and Plugins
      const sampleMcp: ExternalMcpServerRecordDto = {
        id: 'orbit_user:fs',
        name: 'filesystem',
        scope: 'orbit_user',
        transport: { kind: 'stdio', command: 'npx', args: ['-y', 'fs'] },
        env_keys: [],
        masked_env: {},
        masked_headers: {},
        enabled: true,
        editable: true,
        source_path: '~/.orbit/mcp.json',
        last_probe: null
      };
      const mcp8: OrbitMcpRowBinding = {
        loadSeq: 8,
        hostId: 'h1',
        hostSelectionEpoch: 1,
        rootEpoch: 0,
        visibleEpoch: 2,
        scopeKey: '__host__',
        requestCwd: null,
        server: sampleMcp
      };
      const mcp9: OrbitMcpRowBinding = {
        loadSeq: 9,
        hostId: 'h1',
        hostSelectionEpoch: 1,
        rootEpoch: 0,
        visibleEpoch: 2,
        scopeKey: '__host__',
        requestCwd: null,
        server: sampleMcp
      };
      expect(
        canSettleMcpRowWrite(mcp8, true, true, 2, 9, 'h1', '__host__', 'h1', 1, 0, '__host__')
      ).assertTrue();
      const mcpSettled = applySettledMcpToggle([mcp9], 'orbit_user:fs', false);
      expect(mcpSettled[0].server.enabled).assertFalse();
      expect(mcpSettled[0].loadSeq).assertEqual(9);

      const samplePlugin: InstalledPluginDto = {
        manifest: {
          id: 'orbit-lint',
          name: 'Orbit Lint',
          version: '1.0.0',
          description: 'Lint',
          author: 'Orbit',
          wasm_entry: 'plugin.wasm',
          capabilities: { fs_read_globs: [], http_domains: [], hook_events: [] },
          mcp_ops: [],
          ui_slots: []
        },
        enabled: true
      };
      const pl8: OrbitPluginRowBinding = {
        loadSeq: 8,
        hostId: 'h1',
        hostSelectionEpoch: 1,
        rootEpoch: 0,
        visibleEpoch: 2,
        plugin: samplePlugin
      };
      const pl9: OrbitPluginRowBinding = {
        loadSeq: 9,
        hostId: 'h1',
        hostSelectionEpoch: 1,
        rootEpoch: 0,
        visibleEpoch: 2,
        plugin: samplePlugin
      };
      expect(canSettlePluginRowWrite(pl8, true, true, 2, 9, 'h1', 'h1', 1, 0)).assertTrue();
      const plSettled = applySettledPluginToggle([pl9], 'orbit-lint', false);
      expect(plSettled[0].plugin.enabled).assertFalse();
      expect(plSettled[0].loadSeq).assertEqual(9);
      expect(b8m2.item.id).assertEqual('m2');
    });

    it('blocks stale Memory, MCP, Plugin, and Test Push closures after onHidden, aboutToDisappear, h1->h2 (same ID), and h1->h2->h1 ABA (R5-P1-2 & R5-P1-3)', 0, () => {
      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"},{"host_id":"h2","display_name":"Host 2","status":"connected"}],"projects":[],"total_pending_approvals":0}';
      const store = createPr6TestStore(bridge);
      store.selectHost('h1');
      const ep1 = store.hostSelectionEpoch;

      const memItem: ProjectMemoryItemDto = {
        id: 'shared-mem',
        workspace_root: '/repo',
        title: 'H1 Mem',
        content: 'body',
        category: 'convention',
        status: 'hypothesis',
        confidence: 0.9,
        file_paths: [],
        tags: [],
        source_provider: 'claude',
        source_agent_id: 'ag-1',
        source_path: null,
        access_count: 1,
        created_at_ms: 1,
        updated_at_ms: 1,
        last_accessed_ms: 1
      };
      const mcpItem: ExternalMcpServerRecordDto = {
        id: 'orbit_user:fs',
        name: 'filesystem',
        scope: 'orbit_user',
        transport: { kind: 'stdio', command: 'npx', args: ['-y', 'fs'] },
        env_keys: [],
        masked_env: {},
        masked_headers: {},
        enabled: true,
        editable: true,
        source_path: '~/.orbit/mcp.json',
        last_probe: null
      };
      const pluginItem: InstalledPluginDto = {
        manifest: {
          id: 'orbit-lint',
          name: 'Orbit Lint',
          version: '1.0.0',
          description: 'Lint',
          author: 'Orbit',
          wasm_entry: 'plugin.wasm',
          capabilities: { fs_read_globs: [], http_domains: [], hook_events: [] },
          mcp_ops: [],
          ui_slots: []
        },
        enabled: true
      };

      // Captured h1 bindings at render time (`visibleEpoch = 2`, `loadSeq = 1`, `rootEpoch = 0`)
      const h1Mem: OrbitMemoryRowBinding = {
        loadSeq: 1,
        hostId: 'h1',
        hostSelectionEpoch: ep1,
        rootEpoch: 0,
        visibleEpoch: 2,
        scopeKey: 'h1\u0000/repo',
        requestCwd: '/repo',
        item: memItem
      };
      const h1Mcp: OrbitMcpRowBinding = {
        loadSeq: 1,
        hostId: 'h1',
        hostSelectionEpoch: ep1,
        rootEpoch: 0,
        visibleEpoch: 2,
        scopeKey: '__host__',
        requestCwd: null,
        server: mcpItem
      };
      const h1Plugin: OrbitPluginRowBinding = {
        loadSeq: 1,
        hostId: 'h1',
        hostSelectionEpoch: ep1,
        rootEpoch: 0,
        visibleEpoch: 2,
        plugin: pluginItem
      };
      const h1Push = createSettingsControlBinding('h1', ep1, 0, 2, 'notifications_test');

      // Baseline active on mounted visible h1
      expect(isMemoryRowBindingActive(h1Mem, true, true, 2, 1, 'h1', ep1, 0, 'h1\u0000/repo', '/repo', [h1Mem])).assertTrue();
      expect(isMcpRowBindingActive(h1Mcp, true, true, 2, 1, 'h1', ep1, 0, '__host__', [h1Mcp])).assertTrue();
      expect(isPluginRowBindingActive(h1Plugin, true, true, 2, 1, 'h1', ep1, 0, [h1Plugin])).assertTrue();
      expect(isSettingsControlBindingActive(h1Push, true, true, 2, 'h1', ep1, 0, 'notifications_test')).assertTrue();

      // R5-P1-2A: onHidden (`pageVisible = false`, `visibleEpoch = 3`, `loadedListSeq = 0`) rejects ALL 4
      expect(isMemoryRowBindingActive(h1Mem, true, false, 3, 0, 'h1', ep1, 0, 'h1\u0000/repo', '/repo', [])).assertFalse();
      expect(isMcpRowBindingActive(h1Mcp, true, false, 3, 0, 'h1', ep1, 0, '__host__', [])).assertFalse();
      expect(isPluginRowBindingActive(h1Plugin, true, false, 3, 0, 'h1', ep1, 0, [])).assertFalse();
      expect(isSettingsControlBindingActive(h1Push, true, false, 3, 'h1', ep1, 0, 'notifications_test')).assertFalse();

      // R5-P1-2B: onShown (`pageVisible = true`, `visibleEpoch = 4`) STILL rejects pre-hide closures (both while loading AND after fresh load!)
      expect(isMemoryRowBindingActive(h1Mem, true, true, 4, 0, 'h1', ep1, 0, 'h1\u0000/repo', '/repo', [])).assertFalse();
      expect(isMcpRowBindingActive(h1Mcp, true, true, 4, 0, 'h1', ep1, 0, '__host__', [])).assertFalse();
      expect(isPluginRowBindingActive(h1Plugin, true, true, 4, 0, 'h1', ep1, 0, [])).assertFalse();
      expect(isSettingsControlBindingActive(h1Push, true, true, 4, 'h1', ep1, 0, 'notifications_test')).assertFalse();

      // R5-P1-2C: aboutToDisappear (`pageMounted = false`, `pageVisible = false`, `visibleEpoch = 5`) rejects ALL 4
      expect(isMemoryRowBindingActive(h1Mem, false, false, 5, 0, 'h1', ep1, 0, 'h1\u0000/repo', '/repo', [])).assertFalse();
      expect(isMcpRowBindingActive(h1Mcp, false, false, 5, 0, 'h1', ep1, 0, '__host__', [])).assertFalse();
      expect(isPluginRowBindingActive(h1Plugin, false, false, 5, 0, 'h1', ep1, 0, [])).assertFalse();
      expect(isSettingsControlBindingActive(h1Push, false, false, 5, 'h1', ep1, 0, 'notifications_test')).assertFalse();

      // R5-P1-3A: switch h1 -> h2 where h2 has IDENTICAL server (`orbit_user:fs`) & plugin (`orbit-lint`) IDs
      store.selectHost('h2');
      const ep2 = store.hostSelectionEpoch;
      expect(ep2 > ep1).assertTrue();
      const h2Mcp: OrbitMcpRowBinding = {
        loadSeq: 2,
        hostId: 'h2',
        hostSelectionEpoch: ep2,
        rootEpoch: 1,
        visibleEpoch: 2,
        scopeKey: '__host__',
        requestCwd: null,
        server: mcpItem
      };
      const h2Plugin: OrbitPluginRowBinding = {
        loadSeq: 2,
        hostId: 'h2',
        hostSelectionEpoch: ep2,
        rootEpoch: 1,
        visibleEpoch: 2,
        plugin: pluginItem
      };
      expect(isMcpRowBindingActive(h1Mcp, true, true, 2, 2, 'h2', ep2, 1, '__host__', [h2Mcp])).assertFalse();
      expect(isPluginRowBindingActive(h1Plugin, true, true, 2, 2, 'h2', ep2, 1, [h2Plugin])).assertFalse();
      expect(isSettingsControlBindingActive(h1Push, true, true, 2, 'h2', ep2, 1, 'notifications_test')).assertFalse();
      // Fresh h2 bindings work
      expect(isMcpRowBindingActive(h2Mcp, true, true, 2, 2, 'h2', ep2, 1, '__host__', [h2Mcp])).assertTrue();
      expect(isPluginRowBindingActive(h2Plugin, true, true, 2, 2, 'h2', ep2, 1, [h2Plugin])).assertTrue();

      // R5-P1-3B: switch h1 -> h2 -> h1 (ABA) — original h1 closures STILL rejected!
      store.selectHost('h1');
      const ep3 = store.hostSelectionEpoch;
      expect(ep3 > ep2).assertTrue();
      const h1McpFresh: OrbitMcpRowBinding = {
        loadSeq: 3,
        hostId: 'h1',
        hostSelectionEpoch: ep3,
        rootEpoch: 2,
        visibleEpoch: 2,
        scopeKey: '__host__',
        requestCwd: null,
        server: mcpItem
      };
      const h1PluginFresh: OrbitPluginRowBinding = {
        loadSeq: 3,
        hostId: 'h1',
        hostSelectionEpoch: ep3,
        rootEpoch: 2,
        visibleEpoch: 2,
        plugin: pluginItem
      };
      const h1PushFresh = createSettingsControlBinding('h1', ep3, 2, 2, 'notifications_test');
      expect(isMcpRowBindingActive(h1Mcp, true, true, 2, 3, 'h1', ep3, 2, '__host__', [h1McpFresh])).assertFalse();
      expect(isPluginRowBindingActive(h1Plugin, true, true, 2, 3, 'h1', ep3, 2, [h1PluginFresh])).assertFalse();
      expect(isSettingsControlBindingActive(h1Push, true, true, 2, 'h1', ep3, 2, 'notifications_test')).assertFalse();
      // Fresh post-ABA h1 bindings work
      expect(isMcpRowBindingActive(h1McpFresh, true, true, 2, 3, 'h1', ep3, 2, '__host__', [h1McpFresh])).assertTrue();
      expect(isPluginRowBindingActive(h1PluginFresh, true, true, 2, 3, 'h1', ep3, 2, [h1PluginFresh])).assertTrue();
      expect(isSettingsControlBindingActive(h1PushFresh, true, true, 2, 'h1', ep3, 2, 'notifications_test')).assertTrue();
    });

    it('re-selects a valid host directory after hidden host switches and stays empty on 0-directory hosts (R6-P1-1)', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);

      // 1. Hidden during h1 -> h2 switch: onHostChanged clears selectedCwd -> ''; onShown picks h2's directory and loads
      let selectedCwd = '/h1/east';
      const h2Cwds = ['/h2/only '];
      // Simulate hidden host switch clearing selectedCwd
      selectedCwd = '';
      selectedCwd = resolveEffectiveMemoryCwd(selectedCwd, h2Cwds);
      expect(selectedCwd).assertEqual('/h2/only ');
      const h2Res = await store.listProjectMemoriesScoped('h2', selectedCwd, 100);
      expect(h2Res.ok).assertTrue();
      expect(bridge.listMemoriesCalls.length).assertEqual(1);
      expect(bridge.listMemoriesCalls[0]).assertEqual('h2|/h2/only |100');

      // 2. Hidden during h1 -> h2 -> h1 round trip: selectedCwd cleared while hidden; onShown restores h1's first directory and loads
      selectedCwd = '';
      const h1Cwds = ['/h1/east', '/h1/west', '/h1/east\\'];
      selectedCwd = resolveEffectiveMemoryCwd(selectedCwd, h1Cwds);
      expect(selectedCwd).assertEqual('/h1/east');
      const h1Res = await store.listProjectMemoriesScoped('h1', selectedCwd, 100);
      expect(h1Res.ok).assertTrue();
      expect(bridge.listMemoriesCalls.length).assertEqual(2);
      expect(bridge.listMemoriesCalls[1]).assertEqual('h1|/h1/east|100');

      // 3. Preserves exact byte-for-byte cwd (including trailing space/backslash) when still valid for host
      expect(resolveEffectiveMemoryCwd('/h1/east\\', h1Cwds)).assertEqual('/h1/east\\');
      expect(resolveEffectiveMemoryCwd('/h1/west', h1Cwds)).assertEqual('/h1/west');

      // 4. Hidden switch to a host with 0 registered directories stays empty with 0 RPC calls
      selectedCwd = resolveEffectiveMemoryCwd('', []);
      expect(selectedCwd).assertEqual('');
      expect(resolveEffectiveMemoryCwd('/h1/east', [])).assertEqual('');
      expect(bridge.listMemoriesCalls.length).assertEqual(2);
    });

    it('blocks stale Memory CWD chip and header control closures across h1->h2, h1->h2->h1, and onHidden->onShown while allowing fresh chips (R6-P1-2)', 0, () => {
      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"},{"host_id":"h2","display_name":"Host 2","status":"connected"}],"projects":[],"total_pending_approvals":0}';
      const store = createPr6TestStore(bridge);
      store.selectHost('h1');
      const ep1 = store.hostSelectionEpoch;

      const h1Cwds = ['/tmp/h1/east', '/tmp/h1/west', '/tmp/h1/space ', '/tmp/h1/bs\\'];
      const h2Cwds = ['/tmp/h2/repo'];

      // Capture h1's `west` directory chip & refresh/period controls at render time (visibleEpoch = 2, rootEpoch = 0)
      const h1WestChip: OrbitMemoryCwdOptionBinding = createMemoryCwdOptionBinding('h1', ep1, 0, 2, '/tmp/h1/west');
      const h1RefreshCtrl = createSettingsControlBinding('h1', ep1, 0, 2, 'memory_refresh');
      const h1UsagePeriodCtrl = createSettingsControlBinding('h1', ep1, 0, 2, 'usage_period');
      const h1McpScopeCtrl = createSettingsControlBinding('h1', ep1, 0, 2, 'mcp_scope');

      // Active on mounted visible h1
      expect(isMemoryCwdOptionBindingActive(h1WestChip, true, true, 2, 'h1', ep1, 0, h1Cwds)).assertTrue();
      expect(isSettingsControlBindingActive(h1RefreshCtrl, true, true, 2, 'h1', ep1, 0, 'memory_refresh')).assertTrue();
      expect(isSettingsControlBindingActive(h1UsagePeriodCtrl, true, true, 2, 'h1', ep1, 0, 'usage_period')).assertTrue();
      expect(isSettingsControlBindingActive(h1McpScopeCtrl, true, true, 2, 'h1', ep1, 0, 'mcp_scope')).assertTrue();

      // 1. Switch h1 -> h2 (h2 loaded its own repo, does NOT contain h1's west): ALL h1 closures rejected (0 RPC, 0 haptic, list intact)
      store.selectHost('h2');
      const ep2 = store.hostSelectionEpoch;
      expect(ep2 > ep1).assertTrue();
      expect(isMemoryCwdOptionBindingActive(h1WestChip, true, true, 2, 'h2', ep2, 1, h2Cwds)).assertFalse();
      expect(isSettingsControlBindingActive(h1RefreshCtrl, true, true, 2, 'h2', ep2, 1, 'memory_refresh')).assertFalse();
      expect(isSettingsControlBindingActive(h1UsagePeriodCtrl, true, true, 2, 'h2', ep2, 1, 'usage_period')).assertFalse();
      expect(isSettingsControlBindingActive(h1McpScopeCtrl, true, true, 2, 'h2', ep2, 1, 'mcp_scope')).assertFalse();

      // 2. Switch h1 -> h2 -> h1 (ABA): even though `/tmp/h1/west` is back in h1Cwds, old h1 chip & controls STILL rejected!
      store.selectHost('h1');
      const ep3 = store.hostSelectionEpoch;
      expect(ep3 > ep2).assertTrue();
      expect(isMemoryCwdOptionBindingActive(h1WestChip, true, true, 2, 'h1', ep3, 2, h1Cwds)).assertFalse();
      expect(isSettingsControlBindingActive(h1RefreshCtrl, true, true, 2, 'h1', ep3, 2, 'memory_refresh')).assertFalse();
      expect(isSettingsControlBindingActive(h1UsagePeriodCtrl, true, true, 2, 'h1', ep3, 2, 'usage_period')).assertFalse();
      expect(isSettingsControlBindingActive(h1McpScopeCtrl, true, true, 2, 'h1', ep3, 2, 'mcp_scope')).assertFalse();

      // 3. Same host h1: onHidden (visibleEpoch 3) -> onShown (visibleEpoch 4) -> pre-hide chip STILL rejected!
      expect(isMemoryCwdOptionBindingActive(h1WestChip, true, false, 3, 'h1', ep1, 0, h1Cwds)).assertFalse();
      expect(isMemoryCwdOptionBindingActive(h1WestChip, true, true, 4, 'h1', ep1, 0, h1Cwds)).assertFalse();
      expect(isMemoryCwdOptionBindingActive(h1WestChip, false, false, 5, 'h1', ep1, 0, h1Cwds)).assertFalse();

      // 4. Fresh rendered chips on live h1 (preserving trailing space & POSIX backslash verbatim) succeed!
      const freshSpaceChip = createMemoryCwdOptionBinding('h1', ep3, 2, 4, '/tmp/h1/space ');
      const freshBackslashChip = createMemoryCwdOptionBinding('h1', ep3, 2, 4, '/tmp/h1/bs\\');
      expect(isMemoryCwdOptionBindingActive(freshSpaceChip, true, true, 4, 'h1', ep3, 2, h1Cwds)).assertTrue();
      expect(isMemoryCwdOptionBindingActive(freshBackslashChip, true, true, 4, 'h1', ep3, 2, h1Cwds)).assertTrue();
      expect(freshSpaceChip.rawCwd).assertEqual('/tmp/h1/space ');
      expect(freshBackslashChip.rawCwd).assertEqual('/tmp/h1/bs\\');
      // Chip whose rawCwd is no longer in host's directory list is rejected even if epochs match
      const removedChip = createMemoryCwdOptionBinding('h1', ep3, 2, 4, '/tmp/h1/removed');
      expect(isMemoryCwdOptionBindingActive(removedChip, true, true, 4, 'h1', ep3, 2, h1Cwds)).assertFalse();
    });

    it('isolates activeCwd per host so h2 and 0-directory h3 never inherit h1 activeCwd in Memory/MCP/Skills (R7-P1-1)', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"},{"host_id":"h2","display_name":"Host 2","status":"connected"},{"host_id":"h3","display_name":"Host 3","status":"connected"}],"projects":[{"host_id":"h1","cwd":"/tmp/h1/east "},{"host_id":"h2","cwd":"/tmp/h2/repo\\\\"}],"total_pending_approvals":0}';
      const store = createPr6TestStore(bridge);

      // 1. Select h1 and set activeCwd with trailing space verbatim
      store.selectHost('h1');
      store.setActiveCwd('/tmp/h1/east ');
      expect(store.activeCwd).assertEqual('/tmp/h1/east ');
      expect(store.getActiveCwdForHost('h1')).assertEqual('/tmp/h1/east ');
      expect(store.getActiveCwdForHost('h2')).assertEqual('');
      expect(store.getActiveCwdForHost('h3')).assertEqual('');

      // 2. Switch to h2 (has /tmp/h2/repo\): activeCwd resets off h1's path; Memory/MCP/Skills use h2's directory, NEVER /tmp/h1/east
      store.selectHost('h2');
      expect(store.activeCwd).assertEqual('~');
      expect(store.getActiveCwdForHost('h2')).assertEqual('');
      expect(store.getActiveCwdForHost('h1')).assertEqual('/tmp/h1/east ');
      const h2Cwds = ['/tmp/h2/repo\\'];
      const h2MemoryCwd = resolveEffectiveMemoryCwd('', h2Cwds);
      expect(h2MemoryCwd).assertEqual('/tmp/h2/repo\\');
      const h2McpCwd = resolveHostScopedExtensionCwdPure(
        'h2',
        store.selectedHostId,
        store.getActiveCwdForHost('h2'),
        h2Cwds,
        true,
        ''
      );
      expect(h2McpCwd).assertEqual('/tmp/h2/repo\\');
      await store.listExternalMcpServersScoped('h2', h2McpCwd);
      await store.listManagedSkillsScoped('h2', h2McpCwd);
      expect(bridge.listMcpCalls[0]).assertEqual('h2|/tmp/h2/repo\\');
      expect(bridge.listSkillsCalls[0]).assertEqual('h2|/tmp/h2/repo\\');

      // 3. Switch to 0-directory h3: activeCwd does NOT leak h1/h2; Memory stays empty (0 RPC), MCP/Skills degrade to host-only null!
      store.selectHost('h3');
      expect(store.activeCwd).assertEqual('~');
      expect(store.getActiveCwdForHost('h3')).assertEqual('');
      const h3Cwds: string[] = [];
      const h3MemoryCwd = resolveEffectiveMemoryCwd('', h3Cwds);
      expect(h3MemoryCwd).assertEqual('');
      const h3McpCwd = resolveHostScopedExtensionCwdPure(
        'h3',
        store.selectedHostId,
        store.getActiveCwdForHost('h3'),
        h3Cwds,
        true,
        ''
      );
      expect(h3McpCwd).assertNull();
      await store.listExternalMcpServersScoped('h3', h3McpCwd);
      await store.listManagedSkillsScoped('h3', h3McpCwd);
      expect(bridge.listMemoriesCalls.length).assertEqual(0);
      expect(bridge.listMcpCalls[1]).assertEqual('h3|');
      expect(bridge.listSkillsCalls[1]).assertEqual('h3|');

      // 4. Switch back to h1: h1's own exact untrimmed activeCwd is restored!
      store.selectHost('h1');
      expect(store.activeCwd).assertEqual('/tmp/h1/east ');
      expect(store.getActiveCwdForHost('h1')).assertEqual('/tmp/h1/east ');
    });

    it('blocks stale Host Detail route mode closures across onHidden, onHidden->onShown, aboutToDisappear, and same-instance h1->h2->h1 rebind (R7-P1-2)', 0, () => {
      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"},{"host_id":"h2","display_name":"Host 2","status":"connected"}],"projects":[],"total_pending_approvals":0}';
      const store = createPr6TestStore(bridge);
      store.selectHost('h1');
      const ep1 = store.hostSelectionEpoch;

      // Capture h1 route mode binding with hostBindEpoch = 1, visibleEpoch = 2
      const h1RouteCtrl = createSettingsControlBinding('h1', ep1, 1, 2, 'host_route_mode');
      expect(isSettingsControlBindingActive(h1RouteCtrl, true, true, 2, 'h1', ep1, 1, 'host_route_mode')).assertTrue();

      // 1. onHidden (visibleEpoch = 3) -> rejected
      expect(isSettingsControlBindingActive(h1RouteCtrl, true, false, 3, 'h1', ep1, 1, 'host_route_mode')).assertFalse();
      // 2. onHidden -> onShown (visibleEpoch = 4) -> pre-hide closure STILL rejected
      expect(isSettingsControlBindingActive(h1RouteCtrl, true, true, 4, 'h1', ep1, 1, 'host_route_mode')).assertFalse();
      // 3. aboutToDisappear -> rejected
      expect(isSettingsControlBindingActive(h1RouteCtrl, false, false, 5, 'h1', ep1, 1, 'host_route_mode')).assertFalse();
      // 4. Same-instance @Param hostId rebind h1 -> h2 WITHOUT selectHost (ep1 unchanged, hostBindEpoch = 2) -> rejected
      expect(isSettingsControlBindingActive(h1RouteCtrl, true, true, 2, 'h2', ep1, 2, 'host_route_mode')).assertFalse();
      // 5. Same-instance @Param hostId rebind h1 -> h2 -> h1 WITHOUT selectHost (ep1 unchanged, hostBindEpoch = 3) -> old h1 closure STILL rejected!
      expect(isSettingsControlBindingActive(h1RouteCtrl, true, true, 2, 'h1', ep1, 3, 'host_route_mode')).assertFalse();
      // 6. Fresh post-rebind h1 closure (hostBindEpoch = 3, visibleEpoch = 4) -> allowed!
      const freshH1RouteCtrl = createSettingsControlBinding('h1', ep1, 3, 4, 'host_route_mode');
      expect(isSettingsControlBindingActive(freshH1RouteCtrl, true, true, 4, 'h1', ep1, 3, 'host_route_mode')).assertTrue();
    });

    it('blocks stale Personal Agent refresh and config closures across aboutToDisappear, onHidden, h1->h2, and h1->h2->h1 (R7-P1-3)', 0, () => {
      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"},{"host_id":"h2","display_name":"Host 2","status":"connected"}],"projects":[],"total_pending_approvals":0}';
      const store = createPr6TestStore(bridge);
      store.selectHost('h1');
      const ep1 = store.hostSelectionEpoch;

      const h1PaRefresh = createSettingsControlBinding('h1', ep1, 0, 2, 'pa_refresh');
      const h1PaConfig = createSettingsControlBinding('h1', ep1, 0, 2, 'pa_config');
      expect(isSettingsControlBindingActive(h1PaRefresh, true, true, 2, 'h1', ep1, 0, 'pa_refresh')).assertTrue();
      expect(isSettingsControlBindingActive(h1PaConfig, true, true, 2, 'h1', ep1, 0, 'pa_config')).assertTrue();

      // 1. aboutToDisappear -> rejected
      expect(isSettingsControlBindingActive(h1PaRefresh, false, false, 3, 'h1', ep1, 0, 'pa_refresh')).assertFalse();
      expect(isSettingsControlBindingActive(h1PaConfig, false, false, 3, 'h1', ep1, 0, 'pa_config')).assertFalse();

      // 2. onHidden -> onShown -> pre-hide closures rejected
      expect(isSettingsControlBindingActive(h1PaRefresh, true, false, 3, 'h1', ep1, 0, 'pa_refresh')).assertFalse();
      expect(isSettingsControlBindingActive(h1PaRefresh, true, true, 4, 'h1', ep1, 0, 'pa_refresh')).assertFalse();

      // 3. Host switch h1 -> h2 -> rejected
      store.selectHost('h2');
      const ep2 = store.hostSelectionEpoch;
      expect(isSettingsControlBindingActive(h1PaRefresh, true, true, 2, 'h2', ep2, 1, 'pa_refresh')).assertFalse();
      expect(isSettingsControlBindingActive(h1PaConfig, true, true, 2, 'h2', ep2, 1, 'pa_config')).assertFalse();

      // 4. Host switch h1 -> h2 -> h1 (ABA) -> old h1 closures STILL rejected, fresh h1 closures accepted!
      store.selectHost('h1');
      const ep3 = store.hostSelectionEpoch;
      expect(isSettingsControlBindingActive(h1PaRefresh, true, true, 2, 'h1', ep3, 2, 'pa_refresh')).assertFalse();
      expect(isSettingsControlBindingActive(h1PaConfig, true, true, 2, 'h1', ep3, 2, 'pa_config')).assertFalse();
      const freshPaRefresh = createSettingsControlBinding('h1', ep3, 2, 4, 'pa_refresh');
      const freshPaConfig = createSettingsControlBinding('h1', ep3, 2, 4, 'pa_config');
      expect(isSettingsControlBindingActive(freshPaRefresh, true, true, 4, 'h1', ep3, 2, 'pa_refresh')).assertTrue();
      expect(isSettingsControlBindingActive(freshPaConfig, true, true, 4, 'h1', ep3, 2, 'pa_config')).assertTrue();
    });

    it('evaluates host connection predicates and passive refresh reconnect gating accurately', 0, () => {
      expect(isHostConnectionOnline('online_direct')).assertTrue();
      expect(isHostConnectionOnline('online_relay')).assertTrue();
      expect(isHostConnectionOnline(' ONLINE_DIRECT ')).assertTrue();
      expect(isHostConnectionOnline('connecting_direct')).assertFalse();
      expect(isHostConnectionOnline('disconnected')).assertFalse();
      expect(isHostConnectionOnline('')).assertFalse();

      expect(isHostConnectionConnecting('connecting_direct')).assertTrue();
      expect(isHostConnectionConnecting('connecting_relay')).assertTrue();
      expect(isHostConnectionConnecting('connecting')).assertTrue();
      expect(isHostConnectionConnecting('online_relay')).assertFalse();
      expect(isHostConnectionConnecting('disconnected')).assertFalse();

      // Online and connecting hosts MUST NOT reconnect on passive refresh / host switch
      expect(shouldConnectHostOnRefresh('online_direct')).assertFalse();
      expect(shouldConnectHostOnRefresh('online_relay')).assertFalse();
      expect(shouldConnectHostOnRefresh('connecting_direct')).assertFalse();
      expect(shouldConnectHostOnRefresh('connecting_relay')).assertFalse();
      expect(shouldConnectHostOnRefresh('connecting')).assertFalse();

      // Disconnected / offline / unknown / missing hosts SHOULD connect on refresh
      expect(shouldConnectHostOnRefresh('disconnected')).assertTrue();
      expect(shouldConnectHostOnRefresh('offline')).assertTrue();
      expect(shouldConnectHostOnRefresh('')).assertTrue();
      expect(shouldConnectHostOnRefresh(undefined)).assertTrue();
      expect(shouldConnectHostOnRefresh(null)).assertTrue();
      expect(isHostConnectionOnline(undefined)).assertFalse();
      expect(isHostConnectionConnecting(null)).assertFalse();
    });

    it('preserves live host sessions on stage, fleet, git pull-to-refresh and host switch while keeping manual reconnect forced', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson =
        '{"revision":1,"hosts":[' +
        '{"host_id":"h_online","display_name":"Mac Studio","connection_state":"online_relay","via_ssh_tunnel":false,"last_error":null,"active_agents":1,"pending_approvals":0},' +
        '{"host_id":"h_direct","display_name":"Mac Mini","connection_state":"online_direct","via_ssh_tunnel":false,"last_error":null,"active_agents":0,"pending_approvals":0},' +
        '{"host_id":"h_connecting","display_name":"Linux Box","connection_state":"connecting_direct","via_ssh_tunnel":false,"last_error":null,"active_agents":0,"pending_approvals":0},' +
        '{"host_id":"h_offline","display_name":"Lab Server","connection_state":"disconnected","via_ssh_tunnel":false,"last_error":"timeout","active_agents":0,"pending_approvals":0}' +
        '],"projects":[],"total_pending_approvals":0}';
      const store = createPr6TestStore(bridge);
      store.pullRefreshSettleMs = 0;

      // Reset counters after cold-boot initialization
      bridge.connectAllCalls = 0;
      bridge.connectHostCalls = [];
      bridge.refreshHostCalls = [];
      bridge.openTimelineCalls = [];
      bridge.fetchWorkspaceFilesCalls = [];
      bridge.fetchGitStatusCalls = [];

      // 1. Stage pull-to-refresh on online host -> NO connectHost, only in-band refresh
      store.selectHost('h_online');
      expect(bridge.connectHostCalls.length).assertEqual(0);
      bridge.refreshHostCalls = [];
      bridge.fetchWorkspaceFilesCalls = [];
      await store.pullRefreshStageAsync();
      expect(bridge.connectAllCalls).assertEqual(0);
      expect(bridge.connectHostCalls.length).assertEqual(0);
      expect(bridge.refreshHostCalls.length).assertEqual(1);
      expect(bridge.refreshHostCalls[0]).assertEqual('h_online');
      expect(bridge.fetchWorkspaceFilesCalls.length).assertEqual(1);

      // 2. Host switch to another online host -> NO connectHost
      bridge.connectHostCalls = [];
      bridge.refreshHostCalls = [];
      store.selectHost('h_direct');
      expect(bridge.connectHostCalls.length).assertEqual(0);
      expect(bridge.refreshHostCalls.length).assertEqual(1);
      expect(bridge.refreshHostCalls[0]).assertEqual('h_direct');

      // 3. Stage pull-to-refresh on already-connecting host -> does NOT preempt in-flight handshake
      bridge.connectHostCalls = [];
      bridge.refreshHostCalls = [];
      store.selectHost('h_connecting');
      expect(bridge.connectHostCalls.length).assertEqual(0);
      bridge.refreshHostCalls = [];
      await store.pullRefreshStageAsync();
      expect(bridge.connectHostCalls.length).assertEqual(0);
      expect(bridge.refreshHostCalls.length).assertEqual(0);

      // 4. Host switch & stage pull-to-refresh on offline host -> DOES trigger connectHost
      bridge.connectHostCalls = [];
      bridge.refreshHostCalls = [];
      store.selectHost('h_offline');
      expect(bridge.connectHostCalls.length).assertEqual(1);
      expect(bridge.connectHostCalls[0]).assertEqual('h_offline');
      bridge.connectHostCalls = [];
      bridge.refreshHostCalls = [];
      await store.pullRefreshStageAsync();
      expect(bridge.connectHostCalls.length).assertEqual(1);
      expect(bridge.connectHostCalls[0]).assertEqual('h_offline');
      expect(bridge.refreshHostCalls.length).assertEqual(0);

      // 5. Fleet pull-to-refresh (Sidebar / Personal Agent Briefing):
      //    NEVER calls connectAllHosts; ONLY connects disconnected hosts and refreshes online hosts
      bridge.connectAllCalls = 0;
      bridge.connectHostCalls = [];
      bridge.refreshHostCalls = [];
      await store.pullRefreshFleetAsync();
      expect(bridge.connectAllCalls).assertEqual(0);
      expect(bridge.connectHostCalls.length).assertEqual(1);
      expect(bridge.connectHostCalls[0]).assertEqual('h_offline');
      expect(bridge.refreshHostCalls.length).assertEqual(2);
      expect(bridge.refreshHostCalls[0]).assertEqual('h_online');
      expect(bridge.refreshHostCalls[1]).assertEqual('h_direct');

      // 6. Git review pull-to-refresh: online host stays connected; offline host reconnects
      store.selectHost('h_online');
      bridge.connectHostCalls = [];
      bridge.refreshHostCalls = [];
      store.pullRefreshGitReview();
      expect(bridge.connectHostCalls.length).assertEqual(0);
      expect(bridge.refreshHostCalls.length).assertEqual(1);
      expect(bridge.refreshHostCalls[0]).assertEqual('h_online');

      store.selectHost('h_offline');
      bridge.connectHostCalls = [];
      bridge.refreshHostCalls = [];
      store.pullRefreshGitReview();
      expect(bridge.connectHostCalls.length).assertEqual(1);
      expect(bridge.connectHostCalls[0]).assertEqual('h_offline');
      expect(bridge.refreshHostCalls.length).assertEqual(0);

      // 7. Explicit manual reconnectHost() ALWAYS forces connectHost even for online hosts
      bridge.connectHostCalls = [];
      store.reconnectHost('h_online');
      expect(bridge.connectHostCalls.length).assertEqual(1);
      expect(bridge.connectHostCalls[0]).assertEqual('h_online');
    });

    it('flattens turns into typed virtualized rows, reconciles in-place, and consumes Rust hashes & icons', 0, () => {
      // 1. OrbitRichBlockModel consumes Rust precomputed `content_hash` in O(1) and detects plain single-span fast path
      const plainBlk = new OrbitRichBlockModel('paragraph#0', {
        kind: 'paragraph',
        content_hash: '0123456789abcdef',
        spans: [
          {
            text: 'Plain prose paragraph.',
            bold: false,
            italic: false,
            strikethrough: false,
            inline_code: false,
            link_url: null
          }
        ]
      });
      expect(plainBlk.contentSig).assertEqual('paragraph:0123456789abcdef');
      expect(plainBlk.isPlainSingleSpan).assertEqual(true);
      expect(plainBlk.blockVersion).assertEqual(1);

      const richBlk = new OrbitRichBlockModel('paragraph#1', {
        kind: 'paragraph',
        content_hash: 'fedcba9876543210',
        spans: [
          {
            text: 'Bold ',
            bold: true,
            italic: false,
            strikethrough: false,
            inline_code: false,
            link_url: null
          },
          {
            text: 'code',
            bold: false,
            italic: false,
            strikethrough: false,
            inline_code: true,
            link_url: null
          }
        ]
      });
      expect(richBlk.isPlainSingleSpan).assertEqual(false);

      // 2. Rust `ToolStepDescriptorDto.icon_kind` resolves semantic icons without JS string heuristics
      const mcpIcon = resolveToolStepSymbol({
        kind: 'generic',
        icon_kind: 'mcp',
        verb: 'Query',
        target: '',
        secondary_meta: null,
        open_path: null,
        additions: 0,
        deletions: 0,
        exit_code: null,
        is_running: false,
        is_failed: false,
        is_denied: false,
        has_expandable_detail: true
      }, 'opaque_custom_name');
      expect(mcpIcon).assertEqual(OrbitGlyph.PLUG_MCP);

      // 3. Flattening a multi-block turn emits typed rows (`user_prompt`, `md_plain`, `md_code`, `turn_meta`)
      const turn = new OrbitStageTurnModel({
        key: 'turn-perf-1',
        turn_index: 0,
        anchor_seq: 10,
        user_prompt: {
          item_type: 'user_prompt',
          seq: 10,
          message_id: 'm10',
          text: 'Explain Rust',
          display_text: 'Explain Rust'
        },
        is_compaction_command: false,
        folded_steps: [],
        work_counts: {
          edited_file_count: 0,
          created_file_count: 0,
          command_count: 0,
          read_file_count: 0,
          search_count: 0,
          subagent_count: 0,
          mcp_server_count: 0,
          other_tool_count: 0,
          thought_count: 0,
          narration_count: 0,
          action_steps: 0,
          total_steps: 0,
          failed_count: 0,
          denied_count: 0,
          unrecovered_failure_count: 0,
          additions: 0,
          deletions: 0
        },
        work_summary_label: '',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: 2000,
        terminal_reply: null,
        notices: [],
        live_segments: [
          {
            kind: 'assistant_message',
            key: 'seg-a1',
            item: {
              item_type: 'assistant_message',
              seq: 11,
              item_id: 'a11',
              text: 'Intro\n```rust\nfn main() {}\n```',
              streaming: false,
              blocks: [
                {
                  kind: 'paragraph',
                  content_hash: 'aaaa1111bbbb2222',
                  spans: [
                    {
                      text: 'Intro',
                      bold: false,
                      italic: false,
                      strikethrough: false,
                      inline_code: false,
                      link_url: null
                    }
                  ]
                },
                {
                  kind: 'code_block',
                  content_hash: 'cccc3333dddd4444',
                  language: 'rust',
                  raw_code: 'fn main() {}',
                  lines: []
                }
              ]
            }
          }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1000,
        completed_at_ms: 3000,
        has_visible_body: true,
        fork_up_to_seq: 11,
        footer_reply_text: 'Intro',
        effective_work_duration_ms: 2000
      });

      const rows: OrbitStageRow[] = projectTurnToStageRows(turn, {
        turnListIndex: 0,
        isTurnActive: false,
        isLastTurn: true,
        canForkSession: true,
        loadingOlderAtTop: false
      });
      expect(rows.length).assertEqual(4);
      expect(rows[0].kind).assertEqual('user_prompt');
      expect(rows[1].kind).assertEqual('md_plain');
      expect(rows[2].kind).assertEqual('md_code');
      expect(rows[3].kind).assertEqual('turn_meta');
      expect(rows[3].footerReplyText).assertEqual('Intro');
      expect(rows[3].footerForkUpToSeq).assertEqual(11);

      // 4. In-place reconciliation preserves object identity when structure is unchanged
      const firstRowRef = rows[1];
      const nextRows = projectTurnToStageRows(turn, {
        turnListIndex: 0,
        isTurnActive: false,
        isLastTurn: true,
        canForkSession: true,
        loadingOlderAtTop: false
      });
      reconcileStageRowsInPlace(rows, nextRows);
      expect(rows[1] === firstRowRef).assertEqual(true);
    });

    it('projects_mobile_quotas_with_deterministic_multi_account_order_and_noise_filtering', 0, () => {
      const quotas: ProviderQuotaDto[] = [
        {
          provider: 'claude_code',
          status: 'unauthenticated',
          account_slot_id: null,
          account_label: null,
          windows: [],
          credits_remaining: null,
          error: 'Claude OAuth credentials not found',
          updated_at: '2026-12-13T10:00:00Z'
        },
        {
          provider: 'codex',
          status: 'unsupported_auth',
          account_slot_id: null,
          account_label: null,
          windows: [],
          credits_remaining: null,
          error: 'Codex using API key (no subscription quota)',
          updated_at: '2026-12-13T10:00:00Z'
        },
        {
          provider: 'codex',
          status: 'ready',
          account_slot_id: 'slot_10',
          account_label: 'ten@example.com',
          windows: [{ label: 'Codex · Weekly Window', used_percent: 5, resets_at: null }],
          credits_remaining: null,
          error: null,
          updated_at: '2026-12-13T10:00:00Z'
        },
        {
          provider: 'antigravity',
          status: 'ready',
          account_slot_id: 'slot_2',
          account_label: 'two@gmail.com',
          windows: [
            { label: 'Claude and GPT models · Weekly Limit Remaining', used_percent: 15, resets_at: null },
            { label: 'Gemini Models · Five Hour Limit Remaining', used_percent: 80, resets_at: null },
            { label: 'Gemini Models · Unknown Window', used_percent: 0, resets_at: null, unknown: true }
          ],
          credits_remaining: null,
          error: null,
          updated_at: '2026-12-13T10:00:00Z'
        },
        {
          provider: 'antigravity',
          status: 'ready',
          account_slot_id: null,
          account_label: 'main@gmail.com',
          windows: [{ label: 'Gemini Models · Five Hour Limit Remaining', used_percent: 10, resets_at: null }],
          credits_remaining: null,
          error: null,
          updated_at: '2026-12-13T10:00:00Z'
        },
        {
          provider: 'codex',
          status: 'ready',
          account_slot_id: 'slot_2',
          account_label: 'two@example.com',
          windows: [{ label: 'Codex · 5-Hour Window', used_percent: 92, resets_at: null }],
          credits_remaining: null,
          error: null,
          updated_at: '2026-12-13T10:00:00Z'
        },
        {
          provider: 'claude_code',
          status: 'error',
          account_slot_id: 'slot_1',
          account_label: 'work@anthropic.com',
          windows: [],
          credits_remaining: null,
          error: 'HTTP 401 Unauthorized',
          updated_at: '2026-12-13T10:00:00Z'
        }
      ];
      const forecasts: QuotaDepletionForecastDto[] = [
        {
          provider: 'codex',
          account_slot_id: 'slot_2',
          window_label: 'Codex · 5-Hour Window',
          remaining_percent: 8,
          burn_rate_pct_per_hour: 12.0,
          estimated_depletion_secs: 2400,
          resets_in_secs: 7200,
          likely_to_exhaust_before_reset: true
        }
      ];

      const projected = projectMobileQuotas(quotas, forecasts);
      expect(projected.inactiveCount).assertEqual(2);
      expect(projected.errors.length).assertEqual(1);
      expect(projected.errors[0].errorCategory).assertEqual('auth_expired');
      expect(projected.errors[0].showSlotBadge).assertEqual(false);

      // Strict deterministic order independent of used_percent:
      // antigravity::default -> antigravity::slot_2 -> codex::slot_2 -> codex::slot_10
      expect(projected.active.length).assertEqual(4);
      expect(projected.active[0].key).assertEqual('pq::antigravity::default');
      expect(projected.active[0].showSlotBadge).assertEqual(true);
      expect(projected.active[0].isDefaultSlot).assertEqual(true);
      expect(projected.active[1].key).assertEqual('pq::antigravity::slot_2');
      expect(projected.active[1].showSlotBadge).assertEqual(true);
      expect(projected.active[1].isDefaultSlot).assertEqual(false);
      expect(projected.active[2].key).assertEqual('pq::codex::slot_2');
      expect(projected.active[3].key).assertEqual('pq::codex::slot_10');

      // Antigravity groups ordered Gemini Models first, Claude & GPT Models second; unknown stays unknown
      expect(projected.active[1].windowGroups.length).assertEqual(2);
      expect(projected.active[1].windowGroups[0].groupHeading).assertEqual('Gemini Models');
      expect(projected.active[1].windowGroups[1].groupHeading).assertEqual('Claude & GPT Models');
      expect(projected.active[1].windowGroups[0].windows[0].kind).assertEqual('five_hour');
      expect(projected.active[1].windowGroups[0].windows[1].isUnknown).assertEqual(true);
      expect(projected.active[1].windowGroups[0].windows[1].remainingPercentClamped).assertEqual(0);

      // Forecast folded inline onto matching Codex slot_2 window
      const codexWin = projected.active[2].windowGroups[0].windows[0];
      expect(codexWin.kind).assertEqual('five_hour');
      expect(codexWin.paceDurationText).assertEqual('40m');
      expect(codexWin.paceLikelyExhaust).assertEqual(true);
    });

    it('builds_compact_spend_overview_and_unified_breakdown', 0, () => {
      const snap: UsageInsightsSnapshotDto = {
        days: 7,
        total_cost_usd: 12.5,
        total_cache_savings_usd: 0.0,
        total_input_tokens: 100000,
        total_output_tokens: 25000,
        total_cache_read_tokens: 0,
        total_cache_write_tokens: 0,
        total_turns: 10,
        daily: [
          {
            date: '2026-12-12',
            input_tokens: 50000,
            output_tokens: 10000,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            cost_usd: 5.0,
            turns: 4
          },
          {
            date: '2026-12-13',
            input_tokens: 50000,
            output_tokens: 15000,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            cost_usd: 7.5,
            turns: 6
          }
        ],
        by_model: [
          {
            provider: 'claude_code',
            model: 'claude-opus-4-6',
            input_tokens: 80000,
            output_tokens: 20000,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            cost_usd: 10.0,
            turns: 8
          },
          {
            provider: 'codex',
            model: 'gpt-5.4',
            input_tokens: 20000,
            output_tokens: 5000,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            cost_usd: 2.5,
            turns: 2
          }
        ],
        by_project: [
          {
            workspace_cwd: '/Users/dev/Code/orbit',
            cost_usd: 12.5,
            total_tokens: 125000,
            turns: 10
          }
        ],
        forecasts: []
      };

      const overview = buildMobileSpendOverview(snap, 7);
      expect(overview !== null).assertEqual(true);
      if (overview !== null) {
        expect(overview.totalCostText).assertEqual('$12.50');
        expect(overview.perActiveDayText).assertEqual('$6.25');
        expect(overview.hasCacheSavings).assertEqual(false);
        expect(overview.totalTokensCompact).assertEqual('125.0k');
      }

      const byProv = buildMobileBreakdownRows(snap, 'provider');
      expect(byProv.length).assertEqual(2);
      expect(byProv[0].label).assertEqual('Claude Code');
      expect(byProv[0].shareText).assertEqual('80%');
      expect(byProv[1].label).assertEqual('Codex');
      expect(byProv[1].shareText).assertEqual('20%');

      const byProj = buildMobileBreakdownRows(snap, 'project');
      expect(byProj.length).assertEqual(1);
      expect(byProj[0].label).assertEqual('orbit');
    });

    it('throttles silent quota refreshes once cached and forwards lifecycle/power hooks to native core', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      bridge.hostDetailByHost.set(
        'h1',
        '{"host":{"host_id":"h1","hostname":"mac","custom_name":null,"route_mode":"auto","state":"online_relay","agent_count":0,"running_count":0,"attention_count":0,"rtt_ms":12,"daemon_version":"0.15.20","is_local":false,"mesh_participate":true},"agents":[],"workspaces":[],"quotas":[{"provider":"claude_code","account_label":"work","source":"oauth","windows":[],"updated_at_ms":1700000000000}],"models":[],"schedules":[],"acp_agents":[],"cli_harnesses":[],"connected_hosts":[]}'
      );
      const store = createPr6TestStore(bridge);
      store.reloadHost('h1');

      // First silent refresh passes through; immediate second call is throttled within 60s;
      // explicit force=true bypasses cooldown.
      store.refreshQuotasForHostSilent('h1');
      store.refreshQuotasForHostSilent('h1');
      expect(bridge.refreshQuotasCalls.length).assertEqual(1);
      store.refreshQuotasForHostSilent('h1', true);
      expect(bridge.refreshQuotasCalls.length).assertEqual(2);

      // Lifecycle & power hooks forward to native Rust core asynchronously/typed.
      await store.onAppBackgroundAsync();
      expect(bridge.backgroundAsyncCalls).assertEqual(1);
      store.onNetworkStateChanged(false, false);
      store.onNetworkStateChanged(true, true);
      expect(bridge.networkStateCalls.length).assertEqual(2);
      expect(bridge.networkStateCalls[0]).assertEqual('0:wifi');
      expect(bridge.networkStateCalls[1]).assertEqual('1:cell');
      store.onMemoryPressure(false, 3);
      store.onMemoryPressure(true, 0);
      expect(bridge.memoryPressureCalls.length).assertEqual(2);
      expect(bridge.memoryPressureCalls[0]).assertEqual(1);
      expect(bridge.memoryPressureCalls[1]).assertEqual(2);
    });

    it('suppresses compact side-panel sheet reopen on cold hydrate and scope switch while keeping wide-screen docked restore', 0, () => {
      const seed = new OrbitSidePanelStore(0);
      seed.setCompactViewport(false);
      seed.switchScope('host-1', 'ag-1');
      seed.openTab(
        {
          tabId: 'files:host-1::ag-1',
          kind: 'files',
          hostId: 'host-1',
          agentId: 'ag-1',
          cwd: '/repo',
          path: null,
          parentHostId: 'host-1',
          title: 'Files',
          closable: true
        },
        { source: 'user', activate: true }
      );
      expect(seed.isOpen).assertTrue();
      const persisted = seed.serializeState();
      seed.dispose();

      // Compact phone cold launch: tabs stay hydrated, modal sheet NEVER auto-opens.
      const phone = new OrbitSidePanelStore(0);
      phone.setCompactViewport(true);
      expect(phone.hydrateFromJson(persisted)).assertTrue();
      const phoneSnap = phone.switchScope('host-1', 'ag-1');
      expect(phone.isOpen).assertFalse();
      expect(phoneSnap.tabs.length).assertEqual(1);
      expect(phoneSnap.activeTabId).assertEqual('files:host-1::ag-1');
      phone.dispose();

      // Wide-screen tablet/desktop cold launch: docked panel restores open as before.
      const wide = new OrbitSidePanelStore(0);
      wide.setCompactViewport(false);
      expect(wide.hydrateFromJson(persisted)).assertTrue();
      wide.switchScope('host-1', 'ag-1');
      expect(wide.isOpen).assertTrue();
      wide.dispose();
    });

    it('parses localized quota countdowns, space-separated effort labels, slash descriptions, and isolates gitStatus branch by cwd', 0, () => {
      // 1. Quota countdown parsing
      const inSpec = parseQuotaCountdownSpec('Resets in 2h 7m');
      expect(inSpec.kind).assertEqual('in');
      expect(inSpec.duration).assertEqual('2h 7m');
      const soonSpec = parseQuotaCountdownSpec('Resets soon');
      expect(soonSpec.kind).assertEqual('soon');
      const noneSpec = parseQuotaCountdownSpec('   ');
      expect(noneSpec.kind).assertEqual('none');
      const rawSpec = parseQuotaCountdownSpec('Midnight UTC');
      expect(rawSpec.kind).assertEqual('raw');
      expect(rawSpec.duration).assertEqual('Midnight UTC');

      // 2. Space-separated effort labels map to canonical slug for trilingual localization
      expect(normalizeEffortSliderSlug('Extra High')).assertEqual('xhigh');
      expect(normalizeEffortSliderSlug('extra_high')).assertEqual('xhigh');
      expect(normalizeEffortSliderSlug('High')).assertEqual('high');

      // 3. Built-in slash commands map to Resource; custom/MCP commands fall back with backticks stripped
      const builtinDesc = resolveLocalizedSlashCommandDesc('btw', 'fallback');
      expect(typeof builtinDesc !== 'string').assertTrue();
      const customDesc = resolveLocalizedSlashCommandDesc('custom-mcp-tool', 'Run `cargo test` now');
      expect(customDesc).assertEqual('Run cargo test now');

      // 4. resolveWorkspaceBranch never leaks gitStatus.branch from a different cwd
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      store.activeCwd = '/Users/dev/project-b';
      store.gitStatus = {
        cwd: '/Users/dev/project-a',
        is_git_repo: true,
        branch: 'stale/old-branch',
        upstream: null,
        ahead: 0,
        behind: 0,
        files: []
      };
      expect(store.resolveWorkspaceBranch('/Users/dev/project-b')).assertEqual('');
      expect(store.resolveWorkspaceBranch('/Users/dev/project-a')).assertEqual('stale/old-branch');
    });

    it('isolates /btw provider, model, thinking effort, and fast mode from main composer and preserves overrides across clear', 0, async () => {
      const bridge = new FakePr6CoreBridge();
      const store = createPr6TestStore(bridge);
      store.composerProvider = 'antigravity';
      store.composerModel = 'gemini-3-pro';
      store.composerEffort = 'medium';
      store.composerFastMode = false;

      const scope = 'h1::ag1';
      // 1. Scoped model/effort/fastMode selection never mutates Main Stage composer state
      store.selectScopedSideQuestionProvider(scope, 'h1', 'ag1', '/repo', 'codex');
      store.selectScopedSideQuestionModelEffort(scope, 'h1', 'ag1', '/repo', 'codex', 'gpt-5.4', 'xhigh');
      store.toggleScopedSideQuestionFastMode(scope, 'h1', 'ag1', '/repo');

      expect(store.composerProvider).assertEqual('antigravity');
      expect(store.composerModel).assertEqual('gemini-3-pro');
      expect(store.composerEffort).assertEqual('medium');
      expect(store.composerFastMode).assertFalse();

      const pre = store.getScopedSideQuestionState(scope, 'h1', 'ag1', '/repo');
      expect(pre.provider).assertEqual('codex');
      expect(pre.model).assertEqual('gpt-5.4');
      expect(pre.effort).assertEqual('xhigh');
      expect(pre.fastMode).assertTrue();
      expect(pre.hasModelOverride).assertTrue();

      // 2. Submitting sends scoped provider/model/effort/fast_mode and handles thinking_delta + done
      store.submitScopedSideQuestion(scope, 'h1', 'ag1', '/repo', 'What changed?', 'user');
      expect(bridge.sideQuestionReqPayloads.length).assertEqual(1);
      const sentReq = JSON.parse(bridge.sideQuestionReqPayloads[0]) as Record<string, Object>;
      expect(sentReq['provider']).assertEqual('codex');
      expect(sentReq['model']).assertEqual('gpt-5.4');
      expect(sentReq['effort']).assertEqual('xhigh');
      expect(sentReq['fast_mode']).assertEqual(true);
      expect(sentReq['question']).assertEqual('What changed?');

      const cb = bridge.sideQuestionCallbacks[0];
      cb(null, '{"kind":"thinking_delta","request_id":"sq_req_1","text_delta":"Checking git status..."}');
      cb(null, '{"kind":"done","request_id":"sq_req_1","full_text":"Answer: **2 files**.","error":null,"cancelled":false}');

      const settled = store.getScopedSideQuestionState(scope, 'h1', 'ag1', '/repo');
      expect(settled.streaming).assertFalse();
      expect(settled.entries.length).assertEqual(1);
      expect(settled.entries[0].thinking).assertEqual('Checking git status...');
      expect(settled.entries[0].answer).assertEqual('Answer: **2 files**.');
      expect(settled.entries[0].streaming).assertFalse();

      // 3. Clearing history clears entries/draft while preserving user's chosen model/effort override
      store.clearScopedSideQuestion(scope);
      const cleared = store.getScopedSideQuestionState(scope, 'h1', 'ag1', '/repo');
      expect(cleared.entries.length).assertEqual(0);
      expect(cleared.provider).assertEqual('codex');
      expect(cleared.model).assertEqual('gpt-5.4');
      expect(cleared.effort).assertEqual('xhigh');
      expect(cleared.fastMode).assertTrue();
    });

    it('atomically clears fast mode, preserves in-flight model writes across reloads, guards personal agent, and scopes /btw ACP & fast_mode', 0, async () => {
      const h1Detail = '{"host":{"host_id":"h1","display_name":"Host 1","status":"connected","available_providers":["claude_code","codex","acp"]},"agents":[{"agent_id":"ag1","workspace_id":"ws1","cwd":"/repo","title":"Main","provider":"claude_code","provider_label":"Claude Code","model":"claude-opus-5-5","effort":"high","fast_mode":true,"mode":"accept_edits","status":{"state":"idle"},"status_label":"Idle","is_running":false,"is_awaiting_permission":false,"parent_agent_id":null,"latest_seq":1,"updated_at_rfc3339":"2026-01-01T00:00:00Z"},{"agent_id":"ag_acp_a","workspace_id":"ws1","cwd":"/repo","title":"ACP A","provider":"acp","provider_label":"ACP","acp_agent_id":"acp-alpha","model":"alpha-1","effort":null,"fast_mode":false,"mode":"accept_edits","status":{"state":"idle"},"status_label":"Idle","is_running":false,"is_awaiting_permission":false,"parent_agent_id":null,"latest_seq":1,"updated_at_rfc3339":"2026-01-01T00:00:00Z"},{"agent_id":"ag_acp_b","workspace_id":"ws1","cwd":"/repo","title":"ACP B","provider":"acp","provider_label":"ACP","acp_agent_id":"acp-beta","model":"beta-1","effort":null,"fast_mode":false,"mode":"accept_edits","status":{"state":"idle"},"status_label":"Idle","is_running":false,"is_awaiting_permission":false,"parent_agent_id":null,"latest_seq":1,"updated_at_rfc3339":"2026-01-01T00:00:00Z"},{"agent_id":"ag_acp_empty","workspace_id":"ws1","cwd":"/repo","title":"ACP Empty","provider":"acp","provider_label":"ACP","acp_agent_id":"acp-empty","model":null,"effort":null,"fast_mode":false,"mode":"accept_edits","status":{"state":"idle"},"status_label":"Idle","is_running":false,"is_awaiting_permission":false,"parent_agent_id":null,"latest_seq":1,"updated_at_rfc3339":"2026-01-01T00:00:00Z"}],"provider_catalogs":[{"provider":"claude_code","models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5","description":"","is_default":true,"default_effort":"high","supports_fast_mode":true,"thinking_options":[{"effort":"low","label":"Low","is_default":false},{"effort":"high","label":"High","is_default":true}]},{"id":"claude-sonnet-5-5","label":"Claude Sonnet 5.5","description":"","is_default":false,"default_effort":"medium","supports_fast_mode":false,"thinking_options":[{"effort":"medium","label":"Medium","is_default":true},{"effort":"high","label":"High","is_default":false}]}],"configured_default_model":"claude-opus-5-5","configured_default_effort":"high"}],"models_by_provider":{},"acp_agents":[{"spec":{"id":"acp-alpha","name":"Alpha","command":"alpha","args":[],"env":{},"built_in":true},"installed":true,"available_models":[{"id":"alpha-1","label":"Alpha One","description":"","is_default":true,"default_effort":null,"thinking_options":[]}]},{"spec":{"id":"acp-beta","name":"Beta","command":"beta","args":[],"env":{},"built_in":true},"installed":true,"available_models":[{"id":"beta-1","label":"Beta One","description":"","is_default":true,"default_effort":null,"thinking_options":[]}]},{"spec":{"id":"acp-empty","name":"Empty","command":"empty","args":[],"env":{},"built_in":true},"installed":true,"available_models":[]}],"quotas":[],"discovered_projects":[],"workspaces":[]}';
      const staleReloadWithMeta = h1Detail.replace('"title":"Main"', '"title":"Main Updated"');
      const fleet = '{"revision":1,"hosts":[{"host_id":"h1","display_name":"Host 1","status":"connected"}],"projects":[],"total_pending_approvals":0}';

      const bridge = new FakePr6CoreBridge();
      bridge.fleetJson = fleet;
      bridge.hostDetailByHost.set('h1', h1Detail);
      bridge.fallbackCatalogByProvider.set(
        'codex',
        '{"provider":"codex","configured_default_model":"gpt-6.2-sol","configured_default_effort":"high","models":[{"id":"gpt-6.2-sol","label":"GPT-6.2 Sol","description":"","is_default":true,"default_effort":"high","thinking_options":[{"effort":"high","label":"High","is_default":true}]}]}'
      );

      const store = new OrbitHarmonyStore();
      store.bindPreferencesBackendForTest(new InMemoryPr6PrefsBackend());
      store.initializeWithTestBridge(bridge);
      store.selectHost('h1');
      await store.reloadHostAndApplyAsync('h1', false);

      store.isNewSessionDraft = false;
      store.selectedAgentId = 'ag1';
      store.composerProvider = 'claude_code';
      store.composerModel = 'claude-opus-5-5';
      store.composerEffort = 'high';
      store.composerFastMode = true;
      store.currentAgent = store.currentHostDetail !== null && store.currentHostDetail.agents.length > 0
        ? store.currentHostDetail.agents[0]
        : null;

      // 1. Start deterministic in-flight async host reload carrying stale model `claude-opus-5-5` + new title
      bridge.deferHostDetailAsync = true;
      const staleReloadPromise = store.reloadHostAndApplyAsync('h1', false);
      expect(bridge.deferredHostDetailResolvers.length).assertEqual(1);

      // 2. Switch to non-Fast-Mode model -> clears composerFastMode atomically via setAgentConfig (0 separate setAgentFastMode RPCs)
      store.applyProviderModelEffort('claude_code', 'claude-sonnet-5-5', 'high');
      expect(store.composerModel).assertEqual('claude-sonnet-5-5');
      expect(store.composerEffort).assertEqual('high');
      expect(store.composerFastMode).assertFalse();
      expect(bridge.setAgentConfigCalls.length).assertEqual(1);
      expect(bridge.setAgentConfigCalls[0]).assertEqual('h1|ag1|claude-sonnet-5-5|high|fast=0');
      expect(bridge.setAgentFastModeCalls.length).assertEqual(0);

      // 3. Stale reload resolves -> applies unrelated title update while preserving newer model/effort/fastMode on BOTH composer and currentAgent
      const resolveReload1 = bridge.deferredHostDetailResolvers.shift();
      expect(resolveReload1 !== undefined).assertTrue();
      if (resolveReload1 !== undefined) {
        resolveReload1(staleReloadWithMeta);
      }
      await staleReloadPromise;
      expect(store.currentAgent !== null ? store.currentAgent.title : '').assertEqual('Main Updated');
      expect(store.composerModel).assertEqual('claude-sonnet-5-5');
      expect(store.composerEffort).assertEqual('high');
      expect(store.composerFastMode).assertFalse();
      expect(store.currentAgent !== null ? store.currentAgent.model : '').assertEqual('claude-sonnet-5-5');
      expect(store.currentAgent !== null ? store.currentAgent.fast_mode : true).assertFalse();

      // 4. Missing previous currentAgent card still preserves in-flight model write
      store.currentAgent = null;
      const staleReloadNoPrev = store.reloadHostAndApplyAsync('h1', false);
      store.applyProviderModelEffort('claude_code', 'claude-sonnet-5-5', 'medium');
      const resolveReload2 = bridge.deferredHostDetailResolvers.shift();
      expect(resolveReload2 !== undefined).assertTrue();
      if (resolveReload2 !== undefined) {
        resolveReload2(staleReloadWithMeta);
      }
      await staleReloadNoPrev;
      expect(store.composerModel).assertEqual('claude-sonnet-5-5');
      expect(store.composerEffort).assertEqual('medium');
      expect(store.composerFastMode).assertFalse();
      bridge.deferHostDetailAsync = false;

      // 5. Personal Agent blocks BOTH toggleFastMode() and `/fast` slash command, while still allowing disabling an already-on flag
      store.composerModel = 'claude-opus-5-5';
      store.composerFastMode = false;
      const personalLabels: Record<string, string> = {};
      personalLabels['orbit.role'] = 'personal_router';
      store.currentAgent = {
        agent_id: 'ag1',
        workspace_id: 'ws1',
        cwd: '/repo',
        title: 'Personal',
        provider: 'claude_code',
        provider_label: 'Claude Code',
        model: 'claude-opus-5-5',
        effort: 'high',
        fast_mode: false,
        mode: 'accept_edits',
        status: { state: 'idle' },
        status_label: 'Idle',
        is_running: false,
        is_awaiting_permission: false,
        parent_agent_id: null,
        labels: personalLabels,
        latest_seq: 1,
        updated_at_rfc3339: '2026-01-01T00:00:00Z'
      };
      store.toggleFastMode();
      expect(store.composerFastMode).assertFalse();
      store.executeSlashCommand({
        id: 'fast',
        command: '/fast',
        label: 'Fast',
        description: 'Toggle fast mode',
        shortcut_key: null,
        icon_key: 'bolt',
        keywords: [],
        desktop_only: false
      });
      expect(store.composerFastMode).assertFalse();
      expect(bridge.setAgentFastModeCalls.length).assertEqual(0);
      // Disabling an already-enabled flag on Personal Agent remains allowed
      store.composerFastMode = true;
      store.toggleFastMode();
      expect(store.composerFastMode).assertFalse();
      expect(bridge.setAgentFastModeCalls.length).assertEqual(1);

      // 6. Memory-only UI snapshot accessors make 0 synchronous fallback FFI calls on cold cache miss
      bridge.fallbackCatalogCalls = 0;
      const memOnlyCodex = store.modelsForHostProvider('h1', 'codex', null, true);
      expect(memOnlyCodex.length).assertEqual(0);
      expect(bridge.fallbackCatalogCalls).assertEqual(0);

      // Non-memory-only host catalog lookup populates fallback cache cleanly
      const codexFallbackModels = store.modelsForHostProvider('h1', 'codex');
      expect(codexFallbackModels.length).assertEqual(1);
      expect(codexFallbackModels[0].id).assertEqual('gpt-6.2-sol');

      // 7. Scoped ACP lookup resolves the target tab's agent (not main conversation's currentAgent) and never falls back to another ACP impl
      store.currentAgent = store.currentHostDetail !== null ? store.currentHostDetail.agents[1] : null;
      const acpBModels = store.modelsForHostProvider('h1', 'acp', 'ag_acp_b', true);
      expect(acpBModels.length).assertEqual(1);
      expect(acpBModels[0].id).assertEqual('beta-1');
      const acpEmptyModels = store.modelsForHostProvider('h1', 'acp', 'ag_acp_empty', true);
      expect(acpEmptyModels.length).assertEqual(0);

      // 8. `/btw` selecting ACP commits real model ID, and switching to non-Fast-Mode model serializes explicit fast_mode=false
      const btwScope = 'h1::ag_acp_b';
      store.selectScopedSideQuestionProvider(btwScope, 'h1', 'ag_acp_b', '/repo', 'acp');
      const btwAcpState = store.getScopedSideQuestionState(btwScope, 'h1', 'ag_acp_b', '/repo');
      expect(btwAcpState.model).assertEqual('beta-1');
      expect(btwAcpState.effort).assertEqual('');

      const btwFastScope = 'h1::ag1';
      store.selectScopedSideQuestionModelEffort(btwFastScope, 'h1', 'ag1', '/repo', 'claude_code', 'claude-opus-5-5', 'high');
      store.toggleScopedSideQuestionFastMode(btwFastScope, 'h1', 'ag1', '/repo');
      expect(store.getScopedSideQuestionState(btwFastScope, 'h1', 'ag1', '/repo').fastMode).assertTrue();
      bridge.warmSideSessionPayloads = [];
      store.selectScopedSideQuestionModelEffort(btwFastScope, 'h1', 'ag1', '/repo', 'claude_code', 'claude-sonnet-5-5', 'high');
      expect(store.getScopedSideQuestionState(btwFastScope, 'h1', 'ag1', '/repo').fastMode).assertFalse();
      expect(bridge.warmSideSessionPayloads.length).assertEqual(1);
      const warmPayload = JSON.parse(bridge.warmSideSessionPayloads[0]) as Record<string, Object>;
      expect(warmPayload['fast_mode']).assertEqual(false);

      bridge.sideQuestionReqPayloads = [];
      store.submitScopedSideQuestion(btwFastScope, 'h1', 'ag1', '/repo', 'Check fast mode', 'user');
      expect(bridge.sideQuestionReqPayloads.length).assertEqual(1);
      const askPayload = JSON.parse(bridge.sideQuestionReqPayloads[0]) as Record<string, Object>;
      expect(askPayload['fast_mode']).assertEqual(false);
    });
  });
}
