import { OrbitHarmonyCore } from 'liborbit_ohos.so';
import { orbitLogInfo, orbitLogWarn } from './OrbitLogger';
import { OrbitPerfProbe } from './OrbitPerfProbe';
import { utf8BytesOf } from './helpers/OrbitCryptoFsHelpers';

export interface OrbitBridgeOpenOutcome {
  core: OrbitHarmonyCore;
  usedMasterKey: boolean;
}

export interface OrbitStageBridge {
  agentStageDeltaByRequestJsonAsync(reqJson: string): Promise<string>;
  agentStagePrependDeltaJsonAsync?(reqJson: string): Promise<string>;
  agentStageTurnsSliceJson(
    hostId: string,
    agentId: string,
    startTurnIndex: number,
    count: number
  ): string;
  agentStageTurnsSliceJsonAsync?(
    hostId: string,
    agentId: string,
    startTurnIndex: number,
    count: number
  ): Promise<string>;
  loadOlderAgentTimeline(hostId: string, agentId: string, limitEvents: number): boolean;
  loadOlderAgentTimelineAsync?(hostId: string, agentId: string, limitEvents: number): Promise<boolean>;
}

export interface OrbitFleetBridge {
  fleetOverviewJson(): string;
  fleetOverviewJsonAsync(): Promise<string>;
  hostDetailJson(hostId: string): string;
  hostDetailJsonAsync(hostId: string): Promise<string>;
  fleetSidebarByRequestJson(reqJson: string): string;
  fleetSidebarByRequestJsonAsync(reqJson: string): Promise<string>;
}

export interface OrbitPersonalAgentBridge {
  personalAgentBriefingJson(primaryRouterHostId?: string | null): string;
  personalAgentBriefingJsonAsync?(primaryRouterHostId?: string | null): Promise<string>;
  listPersonalAgentActivityJson(
    hostId: string,
    limit: number,
    sinceMs?: number | null
  ): Promise<string>;
}

export interface OrbitComposerDraftBridge {
  getComposerDraftJson(draftKey: string): string | null;
  setComposerDraft(draftKey: string, draftJson: string): void;
  deleteComposerDraft(draftKey: string): void;
}

/**
 * Thin ArkTS V2 bridge around the N-API exports in `liborbit_ohos.so`.
 * Keeps FFI lifecycle, UTF-8 byte encoding, HUKS-backed database opening, and
 * `OrbitPerfProbe` instrumentation centralized in a single boundary layer while
 * keeping Rust `orbit-client-core` as the single ViewModel layer.
 */
export class OrbitCoreBridge
  implements OrbitStageBridge, OrbitFleetBridge, OrbitPersonalAgentBridge, OrbitComposerDraftBridge {
  private readonly coreImpl: OrbitHarmonyCore | null;
  public readonly usedMasterKey: boolean;

  constructor(core: OrbitHarmonyCore | null, usedMasterKey: boolean) {
    this.coreImpl = core;
    this.usedMasterKey = usedMasterKey;
  }

  private get core(): OrbitHarmonyCore {
    if (this.coreImpl === null) {
      throw new Error('OrbitCoreBridge native core unavailable');
    }
    return this.coreImpl;
  }

  public static openWithMasterKeyOrFallback(
    dbPath: string,
    masterKeyB64: string
  ): OrbitCoreBridge {
    const metric = 'ffi.openWithMasterKeyOrFallback';
    OrbitPerfProbe.begin(metric);
    try {
      const trimmedKey = masterKeyB64.trim();
      if (trimmedKey.length > 0) {
        try {
          const secured = OrbitHarmonyCore.newWithMasterKey(dbPath, trimmedKey);
          orbitLogInfo('OrbitBridge', 'Opened OrbitHarmonyCore via newWithMasterKey');
          return new OrbitCoreBridge(secured, true);
        } catch (err) {
          orbitLogWarn('OrbitBridge', 'newWithMasterKey failed; falling back to openWithOptions', err as Object);
        }
      }
      const fallback = OrbitHarmonyCore.openWithOptions(dbPath, true);
      return new OrbitCoreBridge(fallback, false);
    } finally {
      OrbitPerfProbe.end(metric, 0);
    }
  }

  private traceJsonSync(name: string, fn: () => string): string {
    if (!OrbitPerfProbe.isEnabled()) {
      return fn();
    }
    const metric = `ffi.${name}`;
    OrbitPerfProbe.begin(metric);
    let payloadBytes = 0;
    try {
      const result = fn();
      payloadBytes = result.length;
      return result;
    } finally {
      OrbitPerfProbe.end(metric, payloadBytes);
    }
  }

  private traceNullableStringSync(name: string, fn: () => string | null): string | null {
    if (!OrbitPerfProbe.isEnabled()) {
      return fn();
    }
    const metric = `ffi.${name}`;
    OrbitPerfProbe.begin(metric);
    let payloadBytes = 0;
    try {
      const result = fn();
      payloadBytes = result !== null ? result.length : 0;
      return result;
    } finally {
      OrbitPerfProbe.end(metric, payloadBytes);
    }
  }

  private traceBoolSync(name: string, fn: () => boolean): boolean {
    if (!OrbitPerfProbe.isEnabled()) {
      return fn();
    }
    const metric = `ffi.${name}`;
    OrbitPerfProbe.begin(metric);
    try {
      return fn();
    } finally {
      OrbitPerfProbe.end(metric, 0);
    }
  }

  private traceNumberSync(name: string, fn: () => number): number {
    if (!OrbitPerfProbe.isEnabled()) {
      return fn();
    }
    const metric = `ffi.${name}`;
    OrbitPerfProbe.begin(metric);
    try {
      return fn();
    } finally {
      OrbitPerfProbe.end(metric, 0);
    }
  }

  private async traceJsonAsync(name: string, fn: () => Promise<string>): Promise<string> {
    if (!OrbitPerfProbe.isEnabled()) {
      return await fn();
    }
    const metric = `ffi.${name}`;
    const taskId = OrbitPerfProbe.allocTaskId();
    OrbitPerfProbe.begin(metric, taskId);
    let payloadBytes = 0;
    try {
      const result = await fn();
      payloadBytes = result.length;
      return result;
    } finally {
      OrbitPerfProbe.end(metric, payloadBytes, taskId);
    }
  }

  private traceVoidSync(name: string, payloadBytes: number, fn: () => void): void {
    if (!OrbitPerfProbe.isEnabled()) {
      fn();
      return;
    }
    const metric = `ffi.${name}`;
    OrbitPerfProbe.begin(metric);
    try {
      fn();
    } finally {
      OrbitPerfProbe.end(metric, payloadBytes);
    }
  }

  private async traceVoidAsync(name: string, fn: () => Promise<void>): Promise<void> {
    if (!OrbitPerfProbe.isEnabled()) {
      await fn();
      return;
    }
    const metric = `ffi.${name}`;
    const taskId = OrbitPerfProbe.allocTaskId();
    OrbitPerfProbe.begin(metric, taskId);
    try {
      await fn();
    } finally {
      OrbitPerfProbe.end(metric, 0, taskId);
    }
  }

  public raw(): OrbitHarmonyCore {
    return this.core;
  }

  // Event Loop & Lifecycle

  public subscribeEvents(callback: (err: Error | null, payloadJson: string) => void): void {
    this.traceVoidSync('subscribeEvents', 0, (): void => {
      this.core.subscribeEvents((err: Error | null, payloadJson: string): void => {
        const metric = 'event.dispatch';
        OrbitPerfProbe.begin(metric);
        try {
          callback(err, payloadJson);
        } finally {
          OrbitPerfProbe.end(metric, payloadJson.length);
        }
      });
    });
  }

  public onAppForeground(): void {
    this.traceVoidSync('onAppForeground', 0, (): void => {
      this.core.onAppForeground();
    });
  }

  public onAppBackground(): void {
    this.traceVoidSync('onAppBackground', 0, (): void => {
      this.core.onAppBackground();
    });
  }

  public async onAppBackgroundAsync(): Promise<void> {
    await this.traceVoidAsync('onAppBackgroundAsync', async (): Promise<void> => {
      await this.core.onAppBackgroundAsync();
    });
  }

  public onNetworkChanged(): void {
    this.traceVoidSync('onNetworkChanged', 0, (): void => {
      this.core.onNetworkChanged();
    });
  }

  public onNetworkStateChanged(isOnline: boolean, isCellular: boolean): void {
    this.traceVoidSync('onNetworkStateChanged', 0, (): void => {
      this.core.onNetworkStateChanged(isOnline, isCellular);
    });
  }

  public onMemoryPressure(level: number): void {
    this.traceVoidSync('onMemoryPressure', 0, (): void => {
      this.core.onMemoryPressure(level);
    });
  }

  public debugReplayStageDeltasJson(hostId: string, agentId: string, framesJson: string): void {
    this.traceVoidSync('debugReplayStageDeltasJson', framesJson.length, (): void => {
      this.core.debugReplayStageDeltasJson(hostId, agentId, framesJson);
    });
  }

  // Fleet, Host, Sidebar & Stage Hot Paths

  public fleetOverviewJson(): string {
    return this.traceJsonSync('fleetOverviewJson', (): string => {
      return this.core.fleetOverviewJson();
    });
  }

  public async fleetOverviewJsonAsync(): Promise<string> {
    return await this.traceJsonAsync('fleetOverviewJsonAsync', async (): Promise<string> => {
      return await this.core.fleetOverviewJsonAsync();
    });
  }

  public hostDetailJson(hostId: string): string {
    return this.traceJsonSync('hostDetailJson', (): string => {
      return this.core.hostDetailJson(hostId);
    });
  }

  public async hostDetailJsonAsync(hostId: string): Promise<string> {
    return await this.traceJsonAsync('hostDetailJsonAsync', async (): Promise<string> => {
      return await this.core.hostDetailJsonAsync(hostId);
    });
  }

  public fleetSidebarByRequestJson(reqJson: string): string {
    return this.traceJsonSync('fleetSidebarByRequestJson', (): string => {
      return this.core.fleetSidebarByRequestJson(reqJson);
    });
  }

  public async fleetSidebarByRequestJsonAsync(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('fleetSidebarByRequestJsonAsync', async (): Promise<string> => {
      return await this.core.fleetSidebarByRequestJsonAsync(reqJson);
    });
  }

  public fleetSidebarJson(
    sort?: string | null,
    filter?: string | null,
    query?: string | null,
    activeHostId?: string | null,
    activeAgentId?: string | null,
    activeCwd?: string | null
  ): string {
    return this.traceJsonSync('fleetSidebarJson', (): string => {
      return this.core.fleetSidebarJson(sort, filter, query, activeHostId, activeAgentId, activeCwd);
    });
  }

  public agentStageDeltaJson(hostId: string, agentId: string, sinceRevision: number): string {
    return this.traceJsonSync('agentStageDeltaJson', (): string => {
      return this.core.agentStageDeltaJson(hostId, agentId, sinceRevision);
    });
  }

  public agentStageDeltaByRequestJson(reqJson: string): string {
    return this.traceJsonSync('agentStageDeltaByRequestJson', (): string => {
      return this.core.agentStageDeltaByRequestJson(reqJson);
    });
  }

  public async agentStageDeltaByRequestJsonAsync(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('agentStageDeltaByRequestJsonAsync', async (): Promise<string> => {
      return await this.core.agentStageDeltaByRequestJsonAsync(reqJson);
    });
  }

  public async agentStagePrependDeltaJsonAsync(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('agentStagePrependDeltaJsonAsync', async (): Promise<string> => {
      return await this.core.agentStagePrependDeltaJsonAsync(reqJson);
    });
  }

  public agentStageTurnsSliceJson(
    hostId: string,
    agentId: string,
    startTurnIndex: number,
    count: number
  ): string {
    return this.traceJsonSync('agentStageTurnsSliceJson', (): string => {
      return this.core.agentStageTurnsSliceJson(hostId, agentId, startTurnIndex, count);
    });
  }

  public async agentStageTurnsSliceJsonAsync(
    hostId: string,
    agentId: string,
    startTurnIndex: number,
    count: number
  ): Promise<string> {
    return await this.traceJsonAsync('agentStageTurnsSliceJsonAsync', async (): Promise<string> => {
      return await this.core.agentStageTurnsSliceJsonAsync(hostId, agentId, startTurnIndex, count);
    });
  }

  public personalAgentBriefingJson(primaryRouterHostId?: string | null): string {
    return this.traceJsonSync('personalAgentBriefingJson', (): string => {
      return this.core.personalAgentBriefingJson(primaryRouterHostId ?? null);
    });
  }

  public async personalAgentBriefingJsonAsync(
    primaryRouterHostId?: string | null
  ): Promise<string> {
    return await this.traceJsonAsync('personalAgentBriefingJsonAsync', async (): Promise<string> => {
      return await this.core.personalAgentBriefingJsonAsync(primaryRouterHostId ?? null);
    });
  }

  public async listPersonalAgentActivityJson(
    hostId: string,
    limit: number,
    sinceMs?: number | null
  ): Promise<string> {
    return await this.traceJsonAsync('listPersonalAgentActivityJson', async (): Promise<string> => {
      return await this.core.listPersonalAgentActivityJson(hostId, limit, sinceMs ?? null);
    });
  }

  public getComposerDraftJson(draftKey: string): string | null {
    return this.traceNullableStringSync('getComposerDraftJson', (): string | null => {
      return this.core.getComposerDraftJson(draftKey);
    });
  }

  public setComposerDraft(draftKey: string, draftJson: string): void {
    this.traceVoidSync('setComposerDraft', draftJson.length, (): void => {
      this.core.setComposerDraft(draftKey, draftJson);
    });
  }

  public deleteComposerDraft(draftKey: string): void {
    this.traceVoidSync('deleteComposerDraft', 0, (): void => {
      this.core.deleteComposerDraft(draftKey);
    });
  }

  public syncComposerDraftJson(reqJson: string): void {
    this.traceVoidSync('syncComposerDraftJson', reqJson.length, (): void => {
      this.core.syncComposerDraftJson(reqJson);
    });
  }

  public syncedComposerDraftJson(hostId: string, scopeKey: string): string | null {
    return this.traceNullableStringSync('syncedComposerDraftJson', (): string | null => {
      return this.core.syncedComposerDraftJson(hostId, scopeKey);
    });
  }

  public listSyncedComposerDraftsJson(hostId: string): string {
    return this.traceJsonSync('listSyncedComposerDraftsJson', (): string => {
      return this.core.listSyncedComposerDraftsJson(hostId);
    });
  }

  public connectAllHosts(): void {
    this.traceVoidSync('connectAllHosts', 0, (): void => {
      this.core.connectAllHosts();
    });
  }

  public connectHost(hostId: string): void {
    this.traceVoidSync('connectHost', 0, (): void => {
      this.core.connectHost(hostId);
    });
  }

  public refreshHost(hostId: string): void {
    this.traceVoidSync('refreshHost', 0, (): void => {
      this.core.refreshHost(hostId);
    });
  }

  public refreshQuotas(hostId: string): void {
    this.traceVoidSync('refreshQuotas', 0, (): void => {
      this.core.refreshQuotas(hostId);
    });
  }

  public refreshProviderModels(hostId: string, forceRefresh: boolean): void {
    this.traceVoidSync('refreshProviderModels', 0, (): void => {
      this.core.refreshProviderModels(hostId, forceRefresh);
    });
  }

  public discoverLocalDaemonUri(): string | null {
    return this.traceNullableStringSync('discoverLocalDaemonUri', (): string | null => {
      return this.core.discoverLocalDaemonUri();
    });
  }

  public pairHostJson(pairingUri: string): string {
    return this.traceJsonSync('pairHostJson', (): string => {
      return this.core.pairHostJson(pairingUri);
    });
  }

  public removeHost(hostId: string): void {
    this.traceVoidSync('removeHost', 0, (): void => {
      this.core.removeHost(hostId);
    });
  }

  public updateHostConfigJson(
    hostId: string,
    customName?: string | null,
    routeMode?: string | null,
    sshAlias?: string | null,
    remoteDaemonPort?: number | null,
    customDirectEndpoint?: string | null,
    relayUrl?: string | null,
    reconnect?: boolean | null
  ): string {
    return this.traceJsonSync('updateHostConfigJson', (): string => {
      return this.core.updateHostConfigJson(
        hostId,
        customName,
        routeMode,
        sshAlias,
        remoteDaemonPort,
        customDirectEndpoint,
        relayUrl,
        reconnect
      );
    });
  }

  public upsertProjectJson(
    projectId: string | null | undefined,
    hostId: string,
    name: string,
    directoriesJson: string
  ): string {
    return this.traceJsonSync('upsertProjectJson', (): string => {
      return this.core.upsertProjectJson(projectId, hostId, name, directoriesJson);
    });
  }

  public removeProject(projectId: string): void {
    this.traceVoidSync('removeProject', 0, (): void => {
      this.core.removeProject(projectId);
    });
  }

  public organizeProjectWorkspaces(
    hostId: string,
    projectRoot: string,
    agentIds: string[],
    autoApply: boolean
  ): void {
    this.traceVoidSync('organizeProjectWorkspaces', 0, (): void => {
      this.core.organizeProjectWorkspaces(hostId, projectRoot, agentIds, autoApply);
    });
  }

  public listDirectory(hostId: string, path?: string | null): void {
    this.traceVoidSync('listDirectory', 0, (): void => {
      this.core.listDirectory(hostId, path);
    });
  }

  // Threads, Preferences, Models & Composer

  public seedThreadPrefsJson(prefsJson: string): void {
    this.traceVoidSync('seedThreadPrefsJson', prefsJson.length, (): void => {
      this.core.seedThreadPrefsJson(prefsJson);
    });
  }

  public togglePinAgent(hostId: string, agentId: string): boolean {
    return this.traceBoolSync('togglePinAgent', (): boolean => {
      return this.core.togglePinAgent(hostId, agentId);
    });
  }

  public markAgentSeen(hostId: string, agentId: string, seq: number): void {
    this.traceVoidSync('markAgentSeen', 0, (): void => {
      this.core.markAgentSeen(hostId, agentId, seq);
    });
  }

  public markAgentRead(hostId: string, agentId: string): void {
    this.traceVoidSync('markAgentRead', 0, (): void => {
      this.core.markAgentRead(hostId, agentId);
    });
  }

  public markAgentUnread(hostId: string, agentId: string): void {
    this.traceVoidSync('markAgentUnread', 0, (): void => {
      this.core.markAgentUnread(hostId, agentId);
    });
  }

  public openAgentTimeline(hostId: string, agentId: string): void {
    this.traceVoidSync('openAgentTimeline', 0, (): void => {
      this.core.openAgentTimeline(hostId, agentId);
    });
  }

  public async openAgentTimelineAsync(hostId: string, agentId: string): Promise<boolean> {
    const metric = 'ffi.openAgentTimelineAsync';
    OrbitPerfProbe.begin(metric);
    try {
      return await this.core.openAgentTimelineAsync(hostId, agentId);
    } finally {
      OrbitPerfProbe.end(metric, 0);
    }
  }

  public async prewarmAgentTimelineAsync(
    hostId: string,
    agentId: string,
    fetchRemote: boolean,
    warmStageCache: boolean
  ): Promise<boolean> {
    const metric = 'ffi.prewarmAgentTimelineAsync';
    OrbitPerfProbe.begin(metric);
    try {
      return await this.core.prewarmAgentTimelineAsync(hostId, agentId, fetchRemote, warmStageCache);
    } finally {
      OrbitPerfProbe.end(metric, 0);
    }
  }

  public loadOlderAgentTimeline(hostId: string, agentId: string, limitEvents: number): boolean {
    return this.traceBoolSync('loadOlderAgentTimeline', (): boolean => {
      return this.core.loadOlderAgentTimeline(hostId, agentId, limitEvents);
    });
  }

  public async loadOlderAgentTimelineAsync(
    hostId: string,
    agentId: string,
    limitEvents: number
  ): Promise<boolean> {
    const metric = 'ffi.loadOlderAgentTimelineAsync';
    OrbitPerfProbe.begin(metric);
    try {
      return await this.core.loadOlderAgentTimelineAsync(hostId, agentId, limitEvents);
    } finally {
      OrbitPerfProbe.end(metric, 0);
    }
  }

  public fallbackProviderCatalogsJson(): string {
    return this.traceJsonSync('fallbackProviderCatalogsJson', (): string => {
      return this.core.fallbackProviderCatalogsJson();
    });
  }

  public fallbackProviderCatalogJson(provider: string): string {
    return this.traceJsonSync('fallbackProviderCatalogJson', (): string => {
      return this.core.fallbackProviderCatalogJson(provider);
    });
  }

  public resolveModelSelectionJson(reqJson: string): string {
    return this.traceJsonSync('resolveModelSelectionJson', (): string => {
      return this.core.resolveModelSelectionJson(reqJson);
    });
  }

  public defaultEffortDescription(effort: string): string {
    return this.traceJsonSync('defaultEffortDescription', (): string => {
      return this.core.defaultEffortDescription(effort);
    });
  }

  public slashCommandsJson(platform?: string | null, query?: string | null): string {
    return this.traceJsonSync('slashCommandsJson', (): string => {
      return this.core.slashCommandsJson(platform, query);
    });
  }

  public querySlashCommandsJson(reqJson: string): string {
    return this.traceJsonSync('querySlashCommandsJson', (): string => {
      return this.core.querySlashCommandsJson(reqJson);
    });
  }

  public resolveSlashInputJson(reqJson: string): string {
    return this.traceJsonSync('resolveSlashInputJson', (): string => {
      return this.core.resolveSlashInputJson(reqJson);
    });
  }

  public suggestWorkspaceVerifyCommand(hostId: string, cwd: string): string | null {
    return this.core.suggestWorkspaceVerifyCommand(hostId, cwd) ?? null;
  }

  public assessShellCommandRisk(command: string): string {
    return this.core.assessShellCommandRisk(command);
  }

  public assessPermissionSafetyJson(reqJson: string): string {
    return this.core.assessPermissionSafetyJson(reqJson);
  }

  public isPotentiallyDestructiveShellSnippet(command: string): boolean {
    return this.core.isPotentiallyDestructiveShellSnippet(command);
  }

  public resolveNotificationActionsMode(
    permissionRequestId: string | null,
    isPlanApproval: boolean,
    humanOnly: boolean,
    riskLevel: string | null
  ): string {
    return this.core.resolveNotificationActionsMode(
      permissionRequestId,
      isPlanApproval,
      humanOnly,
      riskLevel
    );
  }

  public parseQuotaWindowLabelJson(provider: string, rawLabel: string): string {
    return this.core.parseQuotaWindowLabelJson(provider, rawLabel);
  }

  public resolveQuotaErrorKey(rawError?: string | null): string {
    return this.core.resolveQuotaErrorKey(rawError ?? null);
  }

  public async compactAgentContextV2Json(reqJson: string): Promise<void> {
    await this.core.compactAgentContextV2Json(reqJson);
  }

  public rankMentionCandidatesJson(reqJson: string): string {
    return this.traceJsonSync('rankMentionCandidatesJson', (): string => {
      return this.core.rankMentionCandidatesJson(reqJson);
    });
  }

  public composePromptJson(reqJson: string): string {
    return this.traceJsonSync('composePromptJson', (): string => {
      return this.core.composePromptJson(reqJson);
    });
  }

  public createSessionJson(reqJson: string): string {
    return this.traceJsonSync('createSessionJson', (): string => {
      return this.core.createSessionJson(reqJson);
    });
  }

  public async sendPromptWithMeta(
    hostId: string,
    agentId: string,
    prompt: string,
    displayPrompt?: string | null,
    badgesJson?: string | null,
    messageId?: string | null
  ): Promise<void> {
    await this.traceVoidAsync('sendPromptWithMeta', async (): Promise<void> => {
      await this.core.sendPromptWithMeta(
        hostId,
        agentId,
        prompt,
        displayPrompt,
        badgesJson,
        messageId
      );
    });
  }

  public async sendPromptWithBehaviorJson(reqJson: string): Promise<void> {
    await this.traceVoidAsync('sendPromptWithBehaviorJson', async (): Promise<void> => {
      await this.core.sendPromptWithBehaviorJson(reqJson);
    });
  }

  public enqueuePrompt(
    hostId: string,
    agentId: string,
    prompt: string,
    displayPrompt?: string | null,
    badgesJson?: string | null,
    queueId?: string | null,
    commandInvocationJson?: string | null
  ): string {
    return this.traceJsonSync('enqueuePrompt', (): string => {
      return this.core.enqueuePrompt(
        hostId,
        agentId,
        prompt,
        displayPrompt,
        badgesJson,
        queueId,
        commandInvocationJson
      );
    });
  }

  public async removeQueuedPrompt(hostId: string, agentId: string, queueId: string): Promise<void> {
    await this.traceVoidAsync('removeQueuedPrompt', async (): Promise<void> => {
      await this.core.removeQueuedPrompt(hostId, agentId, queueId);
    });
  }

  public async flushQueuedPromptNow(hostId: string, agentId: string, queueId: string): Promise<void> {
    await this.core.flushQueuedPromptNow(hostId, agentId, queueId);
  }

  public async reorderQueuedPrompts(hostId: string, agentId: string, queueIdsJson: string): Promise<void> {
    await this.core.reorderQueuedPrompts(hostId, agentId, queueIdsJson);
  }

  public interruptAgent(hostId: string, agentId: string): void {
    this.traceVoidSync('interruptAgent', 0, (): void => {
      this.core.interruptAgent(hostId, agentId);
    });
  }

  public interruptAgentAndContinue(hostId: string, agentId: string): void {
    this.traceVoidSync('interruptAgentAndContinue', 0, (): void => {
      this.core.interruptAgentAndContinue(hostId, agentId);
    });
  }

  public setSessionMode(hostId: string, agentId: string, mode: string): void {
    this.traceVoidSync('setSessionMode', 0, (): void => {
      this.core.setSessionMode(hostId, agentId, mode);
    });
  }

  public setAccountDefaultMode(mode: string, updatedAtMs: number = 0): void {
    this.traceVoidSync('setAccountDefaultMode', 0, (): void => {
      this.core.setAccountDefaultMode(mode, updatedAtMs);
    });
  }

  public setAgentConfig(
    hostId: string,
    agentId: string,
    model?: string | null,
    effort?: string | null,
    fastMode?: boolean | null
  ): void {
    this.traceVoidSync('setAgentConfig', 0, (): void => {
      this.core.setAgentConfig(hostId, agentId, model, effort, fastMode);
    });
  }

  public setAgentFastMode(hostId: string, agentId: string, fastMode: boolean): void {
    this.traceVoidSync('setAgentFastMode', 0, (): void => {
      this.core.setAgentFastMode(hostId, agentId, fastMode);
    });
  }

  public switchAgentProvider(
    hostId: string,
    agentId: string,
    provider: string,
    model?: string | null,
    effort?: string | null,
    acpAgentId?: string | null
  ): void {
    this.traceVoidSync('switchAgentProvider', 0, (): void => {
      this.core.switchAgentProvider(hostId, agentId, provider, model, effort, acpAgentId);
    });
  }

  public archiveAgent(hostId: string, agentId: string): void {
    this.traceVoidSync('archiveAgent', 0, (): void => {
      this.core.archiveAgent(hostId, agentId);
    });
  }

  public unarchiveAgent(hostId: string, agentId: string): void {
    this.traceVoidSync('unarchiveAgent', 0, (): void => {
      this.core.unarchiveAgent(hostId, agentId);
    });
  }

  public deleteAgent(hostId: string, agentId: string): void {
    this.traceVoidSync('deleteAgent', 0, (): void => {
      this.core.deleteAgent(hostId, agentId);
    });
  }

  public resolvePermission(
    hostId: string,
    agentId: string,
    permissionRequestId: string,
    decision: string
  ): void {
    this.traceVoidSync('resolvePermission', 0, (): void => {
      this.core.resolvePermission(hostId, agentId, permissionRequestId, decision);
    });
  }

  public async answerQuestion(
    hostId: string,
    agentId: string,
    questionRequestId: string,
    answersJson: string
  ): Promise<void> {
    await this.traceVoidAsync('answerQuestion', async (): Promise<void> => {
      await this.core.answerQuestion(hostId, agentId, questionRequestId, answersJson);
    });
  }

  public async stageAttachmentJson(
    hostId: string,
    filename: string,
    mimeType: string | null | undefined,
    bytes: Uint8Array
  ): Promise<string> {
    return await this.traceJsonAsync('stageAttachmentJson', async (): Promise<string> => {
      return await this.core.stageAttachmentJson(hostId, filename, mimeType, bytes);
    });
  }

  public async rewindAgentJson(
    hostId: string,
    agentId: string,
    toBeforeSeq: number,
    restoreFiles: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('rewindAgentJson', async (): Promise<string> => {
      return await this.core.rewindAgentJson(hostId, agentId, toBeforeSeq, restoreFiles);
    });
  }

  public async previewRewindAgentJson(
    hostId: string,
    agentId: string,
    toSeq: number
  ): Promise<string> {
    return await this.traceJsonAsync('previewRewindAgentJson', async (): Promise<string> => {
      return await this.core.previewRewindAgentJson(hostId, agentId, toSeq);
    });
  }

  public async compactAgentContextJson(hostId: string, agentId: string): Promise<void> {
    await this.traceVoidAsync('compactAgentContextJson', async (): Promise<void> => {
      await this.core.compactAgentContextJson(hostId, agentId);
    });
  }

  public async getContextOccupancyJson(hostId: string, agentId: string): Promise<string> {
    return await this.traceJsonAsync('getContextOccupancyJson', async (): Promise<string> => {
      return await this.core.getContextOccupancyJson(hostId, agentId);
    });
  }

  public async getControlOperationStatusJson(hostId: string, opId: string): Promise<string> {
    return await this.traceJsonAsync('getControlOperationStatusJson', async (): Promise<string> => {
      return await this.core.getControlOperationStatusJson(hostId, opId);
    });
  }

  public updateAgentJson(reqJson: string): void {
    this.traceVoidSync('updateAgentJson', reqJson.length, (): void => {
      this.core.updateAgentJson(reqJson);
    });
  }

  public detachAgent(hostId: string, agentId: string): void {
    this.traceVoidSync('detachAgent', agentId.length, (): void => {
      this.core.detachAgent(hostId, agentId);
    });
  }

  public async forkAgentJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('forkAgentJson', async (): Promise<string> => {
      return await this.core.forkAgentJson(reqJson);
    });
  }

  public exportAgentTranscriptJson(hostId: string, agentId: string, optionsJson: string): string {
    return this.traceJsonSync('exportAgentTranscriptJson', (): string => {
      return this.core.exportAgentTranscriptJson(hostId, agentId, optionsJson);
    });
  }

  public buildSideQuestionContext(hostId: string, agentId: string, maxChars?: number | null): string {
    return this.traceJsonSync('buildSideQuestionContext', (): string => {
      return this.core.buildSideQuestionContext(hostId, agentId, maxChars);
    });
  }

  public askSideQuestion(
    reqJson: string,
    callback: (err: Error | null, payloadJson: string) => void
  ): string {
    return this.traceJsonSync('askSideQuestion', (): string => {
      return this.core.askSideQuestion(reqJson, (err: Error | null, payloadJson: string): void => {
        const metric = 'event.sideQuestion';
        OrbitPerfProbe.begin(metric);
        try {
          callback(err, payloadJson);
        } finally {
          OrbitPerfProbe.end(metric, payloadJson.length);
        }
      });
    });
  }

  public async askSideQuestionAsync(
    reqJson: string,
    callback: (err: Error | null, payloadJson: string) => void
  ): Promise<string> {
    return await this.traceJsonAsync('askSideQuestionAsync', async (): Promise<string> => {
      return await this.core.askSideQuestionAsync(
        reqJson,
        (err: Error | null, payloadJson: string): void => {
          const metric = 'event.sideQuestion';
          OrbitPerfProbe.begin(metric);
          try {
            callback(err, payloadJson);
          } finally {
            OrbitPerfProbe.end(metric, payloadJson.length);
          }
        }
      );
    });
  }

  public async warmSideSessionJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('warmSideSessionJson', async (): Promise<string> => {
      return await this.core.warmSideSessionJson(reqJson);
    });
  }

  public async cancelSideQuestion(hostId: string, requestId: string): Promise<void> {
    await this.traceVoidAsync('cancelSideQuestion', async (): Promise<void> => {
      await this.core.cancelSideQuestion(hostId, requestId);
    });
  }

  public async getSideQuestionThreadJson(
    hostId: string,
    agentId: string | null | undefined,
    cwd: string
  ): Promise<string | null> {
    return await this.core.getSideQuestionThreadJson(hostId, agentId, cwd);
  }

  public async resetSideQuestionThread(
    hostId: string,
    agentId: string | null | undefined,
    cwd: string,
    clearHistory: boolean
  ): Promise<void> {
    await this.traceVoidAsync('resetSideQuestionThread', async (): Promise<void> => {
      await this.core.resetSideQuestionThread(hostId, agentId, cwd, clearHistory);
    });
  }

  public async promoteSideQuestionToSessionJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('promoteSideQuestionToSessionJson', async (): Promise<string> => {
      return await this.core.promoteSideQuestionToSessionJson(reqJson);
    });
  }

  public detectDiagramKind(language: string, source: string): string | null {
    return this.traceNullableStringSync('detectDiagramKind', (): string | null => {
      return this.core.detectDiagramKind(language, source);
    });
  }

  public async renderDiagramJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('renderDiagramJson', async (): Promise<string> => {
      return await this.core.renderDiagramJson(reqJson);
    });
  }

  public hasNativeBinaryBridge(): boolean {
    return this.coreImpl !== null;
  }

  public drainStageBatchPage(): Uint8Array | null {
    if (this.coreImpl === null) {
      return null;
    }
    return this.coreImpl.drainStageBatchPage();
  }

  public async compileDiagramOvdlBinary(
    kind: string,
    source: string,
    isDark: boolean
  ): Promise<Uint8Array | null> {
    if (this.coreImpl === null) {
      return null;
    }
    const metric = 'ffi.compileDiagramOvdlBinary';
    OrbitPerfProbe.begin(metric);
    try {
      return await this.coreImpl.compileDiagramOvdlBinary(kind, source, isDark);
    } finally {
      OrbitPerfProbe.end(metric);
    }
  }

  public compileMathOvdlBinary(
    latex: string,
    displayBlock: boolean,
    baseFontMilliPt: number,
    rgba: number
  ): Uint8Array | null {
    if (this.coreImpl === null) {
      return null;
    }
    try {
      return this.coreImpl.compileMathOvdlBinary(latex, displayBlock, baseFontMilliPt, rgba);
    } catch (_err) {
      return null;
    }
  }

  public highlightUtf8Binary(language: string, initialState: number, code: string): Uint8Array | null {
    if (this.coreImpl === null) {
      return null;
    }
    return this.coreImpl.highlightUtf8Binary(language, initialState, code);
  }

  public scanMarkdownBinary(markdown: string, isStreamingTail: boolean): Uint8Array | null {
    if (this.coreImpl === null) {
      return null;
    }
    return this.coreImpl.scanMarkdownBinary(markdown, isStreamingTail);
  }

  // Terminal

  public startTerminal(hostId: string, cwd: string, cols: number, rows: number): void {
    this.traceVoidSync('startTerminal', 0, (): void => {
      this.core.startTerminal(hostId, cwd, cols, rows);
    });
  }

  public attachTerminal(hostId: string, terminalId: string, slot: number): void {
    this.traceVoidSync('attachTerminal', 0, (): void => {
      this.core.attachTerminal(hostId, terminalId, slot);
    });
  }

  public killTerminal(hostId: string, terminalId: string): void {
    this.traceVoidSync('killTerminal', 0, (): void => {
      this.core.killTerminal(hostId, terminalId);
    });
  }

  public resizeTerminal(hostId: string, cols: number, rows: number): void {
    this.traceVoidSync('resizeTerminal', 0, (): void => {
      this.core.resizeTerminal(hostId, cols, rows);
    });
  }

  public resizeTerminalSlot(hostId: string, slot: number, cols: number, rows: number): void {
    this.traceVoidSync('resizeTerminalSlot', 0, (): void => {
      this.core.resizeTerminalSlot(hostId, slot, cols, rows);
    });
  }

  public terminalScreenJson(hostId: string): string {
    return this.traceJsonSync('terminalScreenJson', (): string => {
      return this.core.terminalScreenJson(hostId);
    });
  }

  public terminalScreenSlotJson(hostId: string, slot: number): string {
    return this.traceJsonSync('terminalScreenSlotJson', (): string => {
      return this.core.terminalScreenSlotJson(hostId, slot);
    });
  }

  public sendTerminalUtf8(hostId: string, slot: number, text: string): void {
    const bytes = utf8BytesOf(text);
    this.traceVoidSync('sendTerminalUtf8', bytes.byteLength, (): void => {
      this.core.sendTerminalBytes(hostId, slot, bytes);
    });
  }

  public sendTerminalBytes(hostId: string, slot: number, bytes: Uint8Array): void {
    this.traceVoidSync('sendTerminalBytes', bytes.byteLength, (): void => {
      this.core.sendTerminalBytes(hostId, slot, bytes);
    });
  }

  // Push & Approvals

  public async registerPushDeviceJson(hostId: string, reqJson: string): Promise<string> {
    return await this.traceJsonAsync('registerPushDeviceJson', async (): Promise<string> => {
      return await this.core.registerPushDeviceJson(hostId, reqJson);
    });
  }

  public async unregisterPushDeviceJson(hostId: string, deviceId: string): Promise<string> {
    return await this.traceJsonAsync('unregisterPushDeviceJson', async (): Promise<string> => {
      return await this.core.unregisterPushDeviceJson(hostId, deviceId);
    });
  }

  public registerPushTokenJson(platform: string, token: string): string {
    return this.traceJsonSync('registerPushTokenJson', (): string => {
      return this.core.registerPushTokenJson(platform, token);
    });
  }

  public pushRegistrationStatusJson(): string {
    return this.traceJsonSync('pushRegistrationStatusJson', (): string => {
      return this.core.pushRegistrationStatusJson();
    });
  }

  public async listPushDevicesJson(hostId: string): Promise<string> {
    return await this.traceJsonAsync('listPushDevicesJson', async (): Promise<string> => {
      return await this.core.listPushDevicesJson(hostId);
    });
  }

  public async updatePushPreferencesJson(hostId: string, reqJson: string): Promise<string> {
    return await this.traceJsonAsync('updatePushPreferencesJson', async (): Promise<string> => {
      return await this.core.updatePushPreferencesJson(hostId, reqJson);
    });
  }

  public async testPushNotificationJson(hostId: string, deviceId: string | null): Promise<string> {
    return await this.traceJsonAsync('testPushNotificationJson', async (): Promise<string> => {
      return await this.core.testPushNotificationJson(hostId, deviceId);
    });
  }

  public async resolvePermissionsBatchJson(
    hostId: string,
    itemsJson: string,
    decision: string
  ): Promise<string> {
    return await this.traceJsonAsync('resolvePermissionsBatchJson', async (): Promise<string> => {
      return await this.core.resolvePermissionsBatchJson(hostId, itemsJson, decision);
    });
  }

  public async resolvePlanApprovalJson(
    hostId: string,
    agentId: string,
    permissionRequestId: string,
    actionJson: string,
    editedPlanMarkdown: string | null,
    feedback: string | null,
    targetModeJson: string
  ): Promise<void> {
    await this.traceVoidAsync('resolvePlanApprovalJson', async (): Promise<void> => {
      await this.core.resolvePlanApprovalJson(
        hostId,
        agentId,
        permissionRequestId,
        actionJson,
        editedPlanMarkdown,
        feedback,
        targetModeJson
      );
    });
  }

  // Search, Files, Workspace Board & Peers

  public searchMessagesJson(query: string, limit: number): string {
    return this.traceJsonSync('searchMessagesJson', (): string => {
      return this.core.searchMessagesJson(query, limit);
    });
  }

  public async searchMessagesJsonAsync(query: string, limit: number): Promise<string> {
    return await this.traceJsonAsync('searchMessagesJsonAsync', async (): Promise<string> => {
      return await this.core.searchMessagesJsonAsync(query, limit);
    });
  }

  public async searchMessagesRemoteJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('searchMessagesRemoteJson', async (): Promise<string> => {
      return await this.core.searchMessagesRemoteJson(reqJson);
    });
  }

  public fetchWorkspaceFiles(hostId: string, cwd: string): void {
    this.traceVoidSync('fetchWorkspaceFiles', 0, (): void => {
      this.core.fetchWorkspaceFiles(hostId, cwd);
    });
  }

  public workspaceFilesJson(hostId: string, cwd: string): string {
    return this.traceJsonSync('workspaceFilesJson', (): string => {
      return this.core.workspaceFilesJson(hostId, cwd);
    });
  }

  public async workspaceFilesJsonAsync(hostId: string, cwd: string): Promise<string> {
    return await this.traceJsonAsync('workspaceFilesJsonAsync', async (): Promise<string> => {
      return await this.core.workspaceFilesJsonAsync(hostId, cwd);
    });
  }

  public async readWorkspaceFileJson(hostId: string, cwd: string, path: string): Promise<string> {
    return await this.traceJsonAsync('readWorkspaceFileJson', async (): Promise<string> => {
      return await this.core.readWorkspaceFileJson(hostId, cwd, path);
    });
  }

  public resolveMediaUrlJson(hostId: string, cwd: string, path: string): string {
    return this.traceJsonSync('resolveMediaUrlJson', (): string => {
      return this.core.resolveMediaUrlJson(hostId, cwd, path);
    });
  }

  public async writeWorkspaceFileJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('writeWorkspaceFileJson', async (): Promise<string> => {
      return await this.core.writeWorkspaceFileJson(reqJson);
    });
  }

  public async createWorkspaceEntryJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('createWorkspaceEntryJson', async (): Promise<string> => {
      return await this.core.createWorkspaceEntryJson(reqJson);
    });
  }

  public async renameWorkspaceEntryJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('renameWorkspaceEntryJson', async (): Promise<string> => {
      return await this.core.renameWorkspaceEntryJson(reqJson);
    });
  }

  public async deleteWorkspaceEntryJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('deleteWorkspaceEntryJson', async (): Promise<string> => {
      return await this.core.deleteWorkspaceEntryJson(reqJson);
    });
  }

  public fetchWorkspaceBoard(hostId: string, workspaceId: string): void {
    this.traceVoidSync('fetchWorkspaceBoard', 0, (): void => {
      this.core.fetchWorkspaceBoard(hostId, workspaceId);
    });
  }

  public workspaceBoardJson(hostId: string, workspaceId: string): string {
    return this.traceJsonSync('workspaceBoardJson', (): string => {
      return this.core.workspaceBoardJson(hostId, workspaceId);
    });
  }

  public updateWorkspaceBoard(
    hostId: string,
    workspaceId: string,
    content: string,
    section?: string | null,
    updatedBy?: string | null
  ): void {
    this.traceVoidSync('updateWorkspaceBoard', content.length, (): void => {
      this.core.updateWorkspaceBoard(hostId, workspaceId, content, section, updatedBy);
    });
  }

  public fetchWorkspaceEvents(hostId: string, workspaceId: string, limit?: number | null): void {
    this.traceVoidSync('fetchWorkspaceEvents', 0, (): void => {
      this.core.fetchWorkspaceEvents(hostId, workspaceId, limit);
    });
  }

  public workspaceEventsJson(hostId: string, workspaceId: string): string {
    return this.traceJsonSync('workspaceEventsJson', (): string => {
      return this.core.workspaceEventsJson(hostId, workspaceId);
    });
  }

  public resolveWorkspaceConflict(
    hostId: string,
    workspaceId: string,
    filePath?: string | null,
    resolution?: string | null
  ): void {
    this.traceVoidSync('resolveWorkspaceConflict', 0, (): void => {
      this.core.resolveWorkspaceConflict(hostId, workspaceId, filePath, resolution);
    });
  }

  public spawnWorkspacePeerJson(reqJson: string): string {
    return this.traceJsonSync('spawnWorkspacePeerJson', (): string => {
      return this.core.spawnWorkspacePeerJson(reqJson);
    });
  }

  // Git

  public fetchGitStatus(hostId: string, cwd: string): void {
    this.traceVoidSync('fetchGitStatus', 0, (): void => {
      this.core.fetchGitStatus(hostId, cwd);
    });
  }

  public fetchGitDiff(
    hostId: string,
    cwd: string,
    path: string | null | undefined,
    staged: boolean
  ): void {
    this.traceVoidSync('fetchGitDiff', 0, (): void => {
      this.core.fetchGitDiff(hostId, cwd, path, staged);
    });
  }

  public parseMarkdownPreviewJson(markdown: string, streaming: boolean): string {
    return this.traceJsonSync('parseMarkdownPreviewJson', (): string => {
      return this.core.parseMarkdownPreviewJson(markdown, streaming);
    });
  }

  public gitReviewJson(
    hostId: string,
    cwd: string,
    path?: string | null,
    staged?: boolean | null
  ): string {
    return this.traceJsonSync('gitReviewJson', (): string => {
      return this.core.gitReviewJson(hostId, cwd, path, staged);
    });
  }

  public async gitStagePathsJson(
    hostId: string,
    cwd: string,
    paths: Array<string>,
    all: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('gitStagePathsJson', async (): Promise<string> => {
      return await this.core.gitStagePathsJson(hostId, cwd, paths, all);
    });
  }

  public async gitUnstagePathsJson(
    hostId: string,
    cwd: string,
    paths: Array<string>,
    all: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('gitUnstagePathsJson', async (): Promise<string> => {
      return await this.core.gitUnstagePathsJson(hostId, cwd, paths, all);
    });
  }

  public async gitCommitJson(
    hostId: string,
    cwd: string,
    message: string,
    amend: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('gitCommitJson', async (): Promise<string> => {
      return await this.core.gitCommitJson(hostId, cwd, message, amend);
    });
  }

  public async gitGenerateCommitMessageJson(hostId: string, cwd: string): Promise<string> {
    return await this.traceJsonAsync('gitGenerateCommitMessageJson', async (): Promise<string> => {
      return await this.core.gitGenerateCommitMessageJson(hostId, cwd);
    });
  }

  public async gitPrStatusJson(hostId: string, cwd: string): Promise<string> {
    return await this.traceJsonAsync('gitPrStatusJson', async (): Promise<string> => {
      return await this.core.gitPrStatusJson(hostId, cwd);
    });
  }

  public async gitCreatePrJson(
    hostId: string,
    cwd: string,
    title: string,
    body: string,
    base: string | null,
    draft: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('gitCreatePrJson', async (): Promise<string> => {
      return await this.core.gitCreatePrJson(hostId, cwd, title, body, base, draft);
    });
  }

  public async gitStashListJson(hostId: string, cwd: string): Promise<string> {
    return await this.traceJsonAsync('gitStashListJson', async (): Promise<string> => {
      return await this.core.gitStashListJson(hostId, cwd);
    });
  }

  public async gitStashSaveJson(
    hostId: string,
    cwd: string,
    message: string | null,
    includeUntracked: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('gitStashSaveJson', async (): Promise<string> => {
      return await this.core.gitStashSaveJson(hostId, cwd, message, includeUntracked);
    });
  }

  public async gitStashPopJson(
    hostId: string,
    cwd: string,
    stashRef: string,
    expectedOid: string | null
  ): Promise<string> {
    return await this.traceJsonAsync('gitStashPopJson', async (): Promise<string> => {
      return await this.core.gitStashPopJson(hostId, cwd, stashRef, expectedOid);
    });
  }

  public async gitConflictsJson(hostId: string, cwd: string): Promise<string> {
    return await this.traceJsonAsync('gitConflictsJson', async (): Promise<string> => {
      return await this.core.gitConflictsJson(hostId, cwd);
    });
  }

  public async gitRebaseStatusJson(hostId: string, cwd: string): Promise<string> {
    return await this.traceJsonAsync('gitRebaseStatusJson', async (): Promise<string> => {
      return await this.core.gitRebaseStatusJson(hostId, cwd);
    });
  }

  public async gitRebaseContinueJson(hostId: string, cwd: string): Promise<string> {
    return await this.traceJsonAsync('gitRebaseContinueJson', async (): Promise<string> => {
      return await this.core.gitRebaseContinueJson(hostId, cwd);
    });
  }

  public async gitRebaseAbortJson(hostId: string, cwd: string): Promise<string> {
    return await this.traceJsonAsync('gitRebaseAbortJson', async (): Promise<string> => {
      return await this.core.gitRebaseAbortJson(hostId, cwd);
    });
  }

  // Router, Mesh, Usage & Subagents

  public async discoverFleetRouterHostsJson(): Promise<string> {
    return await this.traceJsonAsync('discoverFleetRouterHostsJson', async (): Promise<string> => {
      return await this.core.discoverFleetRouterHostsJson();
    });
  }

  public async getRouterConfigJson(hostId: string): Promise<string> {
    return await this.traceJsonAsync('getRouterConfigJson', async (): Promise<string> => {
      return await this.core.getRouterConfigJson(hostId);
    });
  }

  public async updateRouterConfigJson(
    hostId: string,
    configJson: string,
    externalWebhookSecret: string | null,
    activate: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('updateRouterConfigJson', async (): Promise<string> => {
      return await this.core.updateRouterConfigJson(hostId, configJson, externalWebhookSecret, activate);
    });
  }

  public getPrimaryRouterSelectionJson(): string {
    return this.traceJsonSync('getPrimaryRouterSelectionJson', (): string => {
      return this.core.getPrimaryRouterSelectionJson();
    });
  }

  public setPrimaryRouterSelectionJson(selectionJson?: string | null): string {
    return this.traceJsonSync('setPrimaryRouterSelectionJson', (): string => {
      return this.core.setPrimaryRouterSelectionJson(selectionJson ?? null);
    });
  }

  public async getFleetMeshSnapshotJson(): Promise<string> {
    return await this.traceJsonAsync('getFleetMeshSnapshotJson', async (): Promise<string> => {
      return await this.core.getFleetMeshSnapshotJson();
    });
  }

  public async updateMeshPeerJson(
    hostId: string,
    registrationId: string,
    label: string | null,
    enabled: boolean | null
  ): Promise<void> {
    await this.traceVoidAsync('updateMeshPeerJson', async (): Promise<void> => {
      await this.core.updateMeshPeerJson(hostId, registrationId, label, enabled);
    });
  }

  public async getSessionUsageJson(hostId: string, agentId: string): Promise<string> {
    return await this.traceJsonAsync('getSessionUsageJson', async (): Promise<string> => {
      return await this.core.getSessionUsageJson(hostId, agentId);
    });
  }

  public listProviderSubagents(hostId: string, parentAgentId: string): void {
    this.traceVoidSync('listProviderSubagents', 0, (): void => {
      this.core.listProviderSubagents(hostId, parentAgentId);
    });
  }

  public openProviderSubagentTimeline(hostId: string, parentAgentId: string, subagentId: string): void {
    this.traceVoidSync('openProviderSubagentTimeline', 0, (): void => {
      this.core.openProviderSubagentTimeline(hostId, parentAgentId, subagentId);
    });
  }

  public prewarmProviderSubagentTimeline(
    hostId: string,
    parentAgentId: string,
    subagentId: string,
    onlyIfEmpty: boolean
  ): boolean {
    return this.traceBoolSync('prewarmProviderSubagentTimeline', (): boolean => {
      return this.core.prewarmProviderSubagentTimeline(hostId, parentAgentId, subagentId, onlyIfEmpty);
    });
  }

  public providerSubagentTimelineJson(hostId: string, parentAgentId: string, subagentId: string): string {
    return this.traceJsonSync('providerSubagentTimelineJson', (): string => {
      return this.core.providerSubagentTimelineJson(hostId, parentAgentId, subagentId);
    });
  }

  public providerSubagentTurnsJson(
    hostId: string,
    parentAgentId: string,
    subagentId: string,
    fallbackPrompt?: string | null
  ): string {
    return this.traceJsonSync('providerSubagentTurnsJson', (): string => {
      return this.core.providerSubagentTurnsJson(
        hostId,
        parentAgentId,
        subagentId,
        fallbackPrompt ?? null
      );
    });
  }

  public async providerSubagentTurnsJsonAsync(
    hostId: string,
    parentAgentId: string,
    subagentId: string,
    fallbackPrompt?: string | null
  ): Promise<string> {
    return await this.traceJsonAsync('providerSubagentTurnsJsonAsync', async (): Promise<string> => {
      return await this.core.providerSubagentTurnsJsonAsync(
        hostId,
        parentAgentId,
        subagentId,
        fallbackPrompt ?? null
      );
    });
  }

  // Cloud Sync

  public cloudSyncStatusJson(): string {
    return this.traceJsonSync('cloudSyncStatusJson', (): string => {
      return this.core.cloudSyncStatusJson();
    });
  }

  public cloudSyncGeneratePassphrase(): string {
    return this.traceJsonSync('cloudSyncGeneratePassphrase', (): string => {
      return this.core.cloudSyncGeneratePassphrase();
    });
  }

  public cloudSyncSetServerUrlJson(serverUrl: string | null): string {
    return this.traceJsonSync('cloudSyncSetServerUrlJson', (): string => {
      return this.core.cloudSyncSetServerUrlJson(serverUrl);
    });
  }

  public cloudSyncSetAutoSyncJson(enabled: boolean): string {
    return this.traceJsonSync('cloudSyncSetAutoSyncJson', (): string => {
      return this.core.cloudSyncSetAutoSyncJson(enabled);
    });
  }

  public async cloudSyncUnlockWithPassphraseJson(passphrase: string): Promise<string> {
    return await this.traceJsonAsync('cloudSyncUnlockWithPassphraseJson', async (): Promise<string> => {
      return await this.core.cloudSyncUnlockWithPassphraseJson(passphrase);
    });
  }

  public async cloudSyncNowJson(): Promise<string> {
    return await this.traceJsonAsync('cloudSyncNowJson', async (): Promise<string> => {
      return await this.core.cloudSyncNowJson();
    });
  }

  public cloudSyncLogoutJson(clearLocalHosts: boolean): string {
    return this.traceJsonSync('cloudSyncLogoutJson', (): string => {
      return this.core.cloudSyncLogoutJson(clearLocalHosts);
    });
  }

  public cloudSyncExportDeviceLinkUri(): string {
    return this.traceJsonSync('cloudSyncExportDeviceLinkUri', (): string => {
      return this.core.cloudSyncExportDeviceLinkUri();
    });
  }

  public async cloudSyncImportDeviceLinkUriJson(uri: string): Promise<string> {
    return await this.traceJsonAsync('cloudSyncImportDeviceLinkUriJson', async (): Promise<string> => {
      return await this.core.cloudSyncImportDeviceLinkUriJson(uri);
    });
  }

  public async cloudSyncEnableManualPassphraseJson(passphrase: string): Promise<string> {
    return await this.traceJsonAsync('cloudSyncEnableManualPassphraseJson', async (): Promise<string> => {
      return await this.core.cloudSyncEnableManualPassphraseJson(passphrase);
    });
  }

  public async cloudSyncSetManualPassphraseModeJson(requireManual: boolean): Promise<string> {
    return await this.traceJsonAsync('cloudSyncSetManualPassphraseModeJson', async (): Promise<string> => {
      return await this.core.cloudSyncSetManualPassphraseModeJson(requireManual);
    });
  }

  public async cloudSyncStartAuthFlowJson(
    provider: string,
    serverUrlOverride: string | null
  ): Promise<string> {
    return await this.traceJsonAsync('cloudSyncStartAuthFlowJson', async (): Promise<string> => {
      return await this.core.cloudSyncStartAuthFlowJson(provider, serverUrlOverride);
    });
  }

  public async cloudSyncPollAuthFlowJson(
    flowId: string,
    pollSecret: string,
    serverUrlOverride: string | null
  ): Promise<string> {
    return await this.traceJsonAsync('cloudSyncPollAuthFlowJson', async (): Promise<string> => {
      return await this.core.cloudSyncPollAuthFlowJson(flowId, pollSecret, serverUrlOverride);
    });
  }

  // Automations (Schedules, Timers, Goals, Monitors, Workflows) & Daemon Upgrade

  public async createScheduleConfirmedJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('createScheduleConfirmedJson', async (): Promise<string> => {
      return await this.core.createScheduleConfirmedJson(reqJson);
    });
  }

  public createScheduleJson(reqJson: string): void {
    this.traceVoidSync('createScheduleJson', reqJson.length, (): void => {
      this.core.createScheduleJson(reqJson);
    });
  }

  public pauseSchedule(hostId: string, scheduleId: string): void {
    this.traceVoidSync('pauseSchedule', 0, (): void => {
      this.core.pauseSchedule(hostId, scheduleId);
    });
  }

  public resumeSchedule(hostId: string, scheduleId: string): void {
    this.traceVoidSync('resumeSchedule', 0, (): void => {
      this.core.resumeSchedule(hostId, scheduleId);
    });
  }

  public runScheduleOnce(hostId: string, scheduleId: string): void {
    this.traceVoidSync('runScheduleOnce', 0, (): void => {
      this.core.runScheduleOnce(hostId, scheduleId);
    });
  }

  public deleteSchedule(hostId: string, scheduleId: string): void {
    this.traceVoidSync('deleteSchedule', 0, (): void => {
      this.core.deleteSchedule(hostId, scheduleId);
    });
  }

  public fetchScheduleRuns(hostId: string, scheduleId: string, limit?: number | null): void {
    this.traceVoidSync('fetchScheduleRuns', 0, (): void => {
      this.core.fetchScheduleRuns(hostId, scheduleId, limit);
    });
  }

  public scheduleRunsJson(hostId: string, scheduleId: string): string {
    return this.traceJsonSync('scheduleRunsJson', (): string => {
      return this.core.scheduleRunsJson(hostId, scheduleId);
    });
  }

  public async listConditionalTimersJson(
    hostId: string,
    agentId: string | null | undefined,
    includeResolved: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('listConditionalTimersJson', async (): Promise<string> => {
      return await this.core.listConditionalTimersJson(hostId, agentId, includeResolved);
    });
  }

  public async cancelConditionalTimerJson(hostId: string, timerId: string): Promise<string> {
    return await this.traceJsonAsync('cancelConditionalTimerJson', async (): Promise<string> => {
      return await this.core.cancelConditionalTimerJson(hostId, timerId);
    });
  }

  public async fireConditionalTimerNowJson(hostId: string, timerId: string): Promise<string> {
    return await this.traceJsonAsync('fireConditionalTimerNowJson', async (): Promise<string> => {
      return await this.core.fireConditionalTimerNowJson(hostId, timerId);
    });
  }

  public async listGoalRunsJson(hostId: string, agentId?: string | null): Promise<string> {
    return await this.traceJsonAsync('listGoalRunsJson', async (): Promise<string> => {
      return await this.core.listGoalRunsJson(hostId, agentId);
    });
  }

  public async controlGoalRunJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('controlGoalRunJson', async (): Promise<string> => {
      return await this.core.controlGoalRunJson(reqJson);
    });
  }

  public async updateGoalRunJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('updateGoalRunJson', async (): Promise<string> => {
      return await this.core.updateGoalRunJson(reqJson);
    });
  }

  public async listMonitorWatchesJson(hostId: string, agentId?: string | null): Promise<string> {
    return await this.traceJsonAsync('listMonitorWatchesJson', async (): Promise<string> => {
      return await this.core.listMonitorWatchesJson(hostId, agentId);
    });
  }

  public async stopMonitorWatchJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('stopMonitorWatchJson', async (): Promise<string> => {
      return await this.core.stopMonitorWatchJson(reqJson);
    });
  }

  public async listWorkflowRunsJson(hostId: string, includeCompleted: boolean): Promise<string> {
    return await this.traceJsonAsync('listWorkflowRunsJson', async (): Promise<string> => {
      return await this.core.listWorkflowRunsJson(hostId, includeCompleted);
    });
  }

  public async cancelWorkflowRunJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('cancelWorkflowRunJson', async (): Promise<string> => {
      return await this.core.cancelWorkflowRunJson(reqJson);
    });
  }

  public async startGoalJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('startGoalJson', async (): Promise<string> => {
      return await this.core.startGoalJson(reqJson);
    });
  }

  public async createTimerJson(
    hostId: string,
    agentId: string,
    durationSeconds: number,
    prompt: string,
    conditionJson: string
  ): Promise<string> {
    return await this.traceJsonAsync('createTimerJson', async (): Promise<string> => {
      return await this.core.createTimerJson(hostId, agentId, durationSeconds, prompt, conditionJson);
    });
  }

  public async createMonitorJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('createMonitorJson', async (): Promise<string> => {
      return await this.core.createMonitorJson(reqJson);
    });
  }

  public async startWorkflowJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('startWorkflowJson', async (): Promise<string> => {
      return await this.core.startWorkflowJson(reqJson);
    });
  }

  public async upgradeHostDaemonOverWire(hostId: string, targetVersion: string | null): Promise<string> {
    return await this.traceJsonAsync('upgradeHostDaemonOverWire', async (): Promise<string> => {
      return await this.core.upgradeHostDaemonOverWire(hostId, targetVersion);
    });
  }

  // PR-5 Tools, Terminal Delta, Highlight, Workspace v2, Dev Scripts & Worktree Handoff

  public async gitPushJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('gitPushJson', async (): Promise<string> => {
      return await this.core.gitPushJson(reqJson);
    });
  }

  public async gitDiscardFilesJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('gitDiscardFilesJson', async (): Promise<string> => {
      return await this.core.gitDiscardFilesJson(reqJson);
    });
  }

  public highlightWorkspaceCodeJson(reqJson: string): string {
    return this.traceJsonSync('highlightWorkspaceCodeJson', (): string => {
      return this.core.highlightWorkspaceCodeJson(reqJson);
    });
  }

  public async highlightWorkspaceCodeJsonAsync(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('highlightWorkspaceCodeJsonAsync', async (): Promise<string> => {
      return await this.core.highlightWorkspaceCodeJsonAsync(reqJson);
    });
  }

  public terminalScreenDeltaSlotJson(hostId: string, slot: number, sinceRevision: number): string {
    return this.traceJsonSync('terminalScreenDeltaSlotJson', (): string => {
      return this.core.terminalScreenDeltaSlotJson(hostId, slot, sinceRevision);
    });
  }

  public createWorkspaceV2Json(reqJson: string): void {
    this.traceVoidSync('createWorkspaceV2Json', reqJson.length, (): void => {
      this.core.createWorkspaceV2Json(reqJson);
    });
  }

  public async archiveWorkspaceV2Json(
    hostId: string,
    workspaceId: string,
    keepAgentsUnclassified: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('archiveWorkspaceV2Json', async (): Promise<string> => {
      return await this.core.archiveWorkspaceV2Json(hostId, workspaceId, keepAgentsUnclassified);
    });
  }

  public async unarchiveWorkspaceJson(hostId: string, workspaceId: string): Promise<string> {
    return await this.traceJsonAsync('unarchiveWorkspaceJson', async (): Promise<string> => {
      return await this.core.unarchiveWorkspaceJson(hostId, workspaceId);
    });
  }

  public async renameWorkspaceConfirmedJson(
    hostId: string,
    workspaceId: string,
    title: string
  ): Promise<string> {
    return await this.traceJsonAsync('renameWorkspaceConfirmedJson', async (): Promise<string> => {
      return await this.core.renameWorkspaceConfirmedJson(hostId, workspaceId, title);
    });
  }

  public requestWorkspaceScripts(hostId: string, workspaceId: string): void {
    this.traceVoidSync('requestWorkspaceScripts', workspaceId.length, (): void => {
      this.core.requestWorkspaceScripts(hostId, workspaceId);
    });
  }

  public startWorkspaceScriptJson(hostId: string, workspaceId: string, scriptName: string): void {
    this.traceVoidSync('startWorkspaceScriptJson', scriptName.length, (): void => {
      this.core.startWorkspaceScriptJson(hostId, workspaceId, scriptName);
    });
  }

  public stopWorkspaceScriptJson(hostId: string, workspaceId: string, scriptName: string): void {
    this.traceVoidSync('stopWorkspaceScriptJson', scriptName.length, (): void => {
      this.core.stopWorkspaceScriptJson(hostId, workspaceId, scriptName);
    });
  }

  public async previewWorktreeHandoffJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('previewWorktreeHandoffJson', async (): Promise<string> => {
      return await this.core.previewWorktreeHandoffJson(reqJson);
    });
  }

  public async executeWorktreeHandoffJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('executeWorktreeHandoffJson', async (): Promise<string> => {
      return await this.core.executeWorktreeHandoffJson(reqJson);
    });
  }

  public async readWorkspaceFileRequestJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('readWorkspaceFileRequestJson', async (): Promise<string> => {
      return await this.core.readWorkspaceFileRequestJson(reqJson);
    });
  }

  public async updateWorkspaceBoardCasJson(reqJson: string): Promise<string> {
    return await this.traceJsonAsync('updateWorkspaceBoardCasJson', async (): Promise<string> => {
      return await this.core.updateWorkspaceBoardCasJson(reqJson);
    });
  }

  public startTerminalSlot(hostId: string, cwd: string, cols: number, rows: number, slot: number): void {
    this.traceVoidSync('startTerminalSlot', cwd.length, (): void => {
      this.core.startTerminalSlot(hostId, cwd, cols, rows, slot);
    });
  }

  // PR-6 Settings, Fleet Relay, Guardian, Permission Rules, ACP Registry & Tier-2 Extensions

  public applyRelayToFleet(rawRelayUrl: string): number {
    return this.traceNumberSync('applyRelayToFleet', (): number => {
      return this.core.applyRelayToFleet(rawRelayUrl);
    });
  }

  public exportHostPairingUri(hostId: string): string {
    return this.traceJsonSync('exportHostPairingUri', (): string => {
      return this.core.exportHostPairingUri(hostId);
    });
  }

  public async getUsageInsightsJson(hostId: string, days: number): Promise<string> {
    return await this.traceJsonAsync('getUsageInsightsJson', async (): Promise<string> => {
      return await this.core.getUsageInsightsJson(hostId, days);
    });
  }

  public async listExternalMcpServersJson(hostId: string, cwd?: string | null): Promise<string> {
    return await this.traceJsonAsync('listExternalMcpServersJson', async (): Promise<string> => {
      return await this.core.listExternalMcpServersJson(hostId, cwd);
    });
  }

  public async toggleExternalMcpServerJson(
    hostId: string,
    serverId: string,
    enabled: boolean,
    cwd?: string | null
  ): Promise<void> {
    await this.traceVoidAsync('toggleExternalMcpServerJson', async (): Promise<void> => {
      await this.core.toggleExternalMcpServerJson(hostId, serverId, enabled, cwd);
    });
  }

  public async listManagedSkillsJson(hostId: string, cwd?: string | null): Promise<string> {
    return await this.traceJsonAsync('listManagedSkillsJson', async (): Promise<string> => {
      return await this.core.listManagedSkillsJson(hostId, cwd);
    });
  }

  public async listProjectMemoriesJson(hostId: string, cwd: string, limit: number): Promise<string> {
    return await this.traceJsonAsync('listProjectMemoriesJson', async (): Promise<string> => {
      return await this.core.listProjectMemoriesJson(hostId, cwd, limit);
    });
  }

  public async confirmProjectMemoryJson(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<void> {
    await this.traceVoidAsync('confirmProjectMemoryJson', async (): Promise<void> => {
      await this.core.confirmProjectMemoryJson(hostId, memoryId, cwd);
    });
  }

  public async deleteProjectMemoryJson(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<void> {
    await this.traceVoidAsync('deleteProjectMemoryJson', async (): Promise<void> => {
      await this.core.deleteProjectMemoryJson(hostId, memoryId, cwd);
    });
  }

  public async listPluginsJson(hostId: string): Promise<string> {
    return await this.traceJsonAsync('listPluginsJson', async (): Promise<string> => {
      return await this.core.listPluginsJson(hostId);
    });
  }

  public async setPluginEnabledJson(hostId: string, pluginId: string, enabled: boolean): Promise<void> {
    await this.traceVoidAsync('setPluginEnabledJson', async (): Promise<void> => {
      await this.core.setPluginEnabledJson(hostId, pluginId, enabled);
    });
  }

  public async getSandboxConfigJson(hostId: string): Promise<string> {
    return await this.traceJsonAsync('getSandboxConfigJson', async (): Promise<string> => {
      return await this.core.getSandboxConfigJson(hostId);
    });
  }

  public async getGuardianConfigJson(hostId: string): Promise<string> {
    return await this.traceJsonAsync('getGuardianConfigJson', async (): Promise<string> => {
      return await this.core.getGuardianConfigJson(hostId);
    });
  }

  public async updateGuardianConfigJson(hostId: string, configJson: string): Promise<string> {
    return await this.traceJsonAsync('updateGuardianConfigJson', async (): Promise<string> => {
      return await this.core.updateGuardianConfigJson(hostId, configJson);
    });
  }

  public async listPermissionRulesJson(hostId: string, projectCwd?: string | null): Promise<string> {
    return await this.traceJsonAsync('listPermissionRulesJson', async (): Promise<string> => {
      return await this.core.listPermissionRulesJson(hostId, projectCwd);
    });
  }

  public async upsertPermissionRuleJson(hostId: string, ruleJson: string): Promise<string> {
    return await this.traceJsonAsync('upsertPermissionRuleJson', async (): Promise<string> => {
      return await this.core.upsertPermissionRuleJson(hostId, ruleJson);
    });
  }

  public async deletePermissionRuleJson(hostId: string, ruleId: string): Promise<string> {
    return await this.traceJsonAsync('deletePermissionRuleJson', async (): Promise<string> => {
      return await this.core.deletePermissionRuleJson(hostId, ruleId);
    });
  }

  public listAcpAgentsJson(hostId: string): string {
    return this.traceJsonSync('listAcpAgentsJson', (): string => {
      return this.core.listAcpAgentsJson(hostId);
    });
  }

  public refreshAcpAgents(hostId: string): void {
    this.traceVoidSync('refreshAcpAgents', hostId.length, (): void => {
      this.core.refreshAcpAgents(hostId);
    });
  }

  public async refreshAcpRegistryJson(hostId: string, registryUrl?: string | null): Promise<string> {
    return await this.traceJsonAsync('refreshAcpRegistryJson', async (): Promise<string> => {
      return await this.core.refreshAcpRegistryJson(hostId, registryUrl);
    });
  }

  public async testAcpAgentJson(
    hostId: string,
    agentId: string,
    cwd?: string | null
  ): Promise<string> {
    return await this.traceJsonAsync('testAcpAgentJson', async (): Promise<string> => {
      return await this.core.testAcpAgentJson(hostId, agentId, cwd);
    });
  }

  public async upsertCustomAcpAgentJson(hostId: string, specJson: string): Promise<string> {
    return await this.traceJsonAsync('upsertCustomAcpAgentJson', async (): Promise<string> => {
      return await this.core.upsertCustomAcpAgentJson(hostId, specJson);
    });
  }

  public async deleteCustomAcpAgentJson(hostId: string, agentId: string): Promise<string> {
    return await this.traceJsonAsync('deleteCustomAcpAgentJson', async (): Promise<string> => {
      return await this.core.deleteCustomAcpAgentJson(hostId, agentId);
    });
  }

  public async getTaskRoutingPolicyJson(hostId: string): Promise<string> {
    return await this.traceJsonAsync('getTaskRoutingPolicyJson', async (): Promise<string> => {
      return await this.core.getTaskRoutingPolicyJson(hostId);
    });
  }

  public async refreshRecommendedTaskRoutingJson(
    hostId: string,
    sourceUrl?: string | null,
    resetCustomOverrides: boolean = false
  ): Promise<string> {
    return await this.traceJsonAsync('refreshRecommendedTaskRoutingJson', async (): Promise<string> => {
      return await this.core.refreshRecommendedTaskRoutingJson(hostId, sourceUrl ?? null, resetCustomOverrides);
    });
  }

  public async listCliHarnessesJson(hostId: string, includeAcp: boolean): Promise<string> {
    return await this.traceJsonAsync('listCliHarnessesJson', async (): Promise<string> => {
      return await this.core.listCliHarnessesJson(hostId, includeAcp);
    });
  }

  public async updateCliHarnessesJson(
    hostId: string,
    harnessIdsJson: string,
    includeAcp: boolean,
    refreshModels: boolean
  ): Promise<string> {
    return await this.traceJsonAsync('updateCliHarnessesJson', async (): Promise<string> => {
      return await this.core.updateCliHarnessesJson(hostId, harnessIdsJson, includeAcp, refreshModels);
    });
  }

  public async refreshProviderModelsNowJson(hostId: string, forceRefresh: boolean): Promise<string> {
    return await this.traceJsonAsync('refreshProviderModelsNowJson', async (): Promise<string> => {
      return await this.core.refreshProviderModelsNowJson(hostId, forceRefresh);
    });
  }

  public getUiPreferencesJson(): string {
    return this.traceJsonSync('getUiPreferencesJson', (): string => {
      return this.core.getUiPreferencesJson();
    });
  }

  public updateUiPreferencesJson(patchJson: string): string {
    return this.traceJsonSync('updateUiPreferencesJson', (): string => {
      return this.core.updateUiPreferencesJson(patchJson);
    });
  }

  public seedUiPreferencesJson(patchJson: string): string {
    return this.traceJsonSync('seedUiPreferencesJson', (): string => {
      return this.core.seedUiPreferencesJson(patchJson);
    });
  }

  public reorderPinnedAgentsJson(orderedKeysJson: string): string {
    return this.traceJsonSync('reorderPinnedAgentsJson', (): string => {
      return this.core.reorderPinnedAgentsJson(orderedKeysJson);
    });
  }

  public summarizeStageActivityWaveJson(reqJson: string): string | null {
    return this.core.summarizeStageActivityWaveJson(reqJson);
  }

  public disambiguateFilePathsJson(pathsJson: string): string {
    return this.core.disambiguateFilePathsJson(pathsJson);
  }

  public canonicalSideQuestionScopeKey(
    hostId: string,
    agentId: string | null = null,
    cwd: string | null = null,
    threadKey: string | null = null
  ): string {
    return this.core.canonicalSideQuestionScopeKey(hostId, agentId, cwd, threadKey);
  }

  public collectOverviewSideQuestionEntriesJson(threadsJson: string): string {
    return this.core.collectOverviewSideQuestionEntriesJson(threadsJson);
  }

  public classifyExternalLink(rawUrl: string): string {
    return this.core.classifyExternalLink(rawUrl);
  }

  public isValidHttpsReferenceUrl(rawUrl: string): boolean {
    return this.core.isValidHttpsReferenceUrl(rawUrl);
  }

  public parseOrbitLinkTargetJson(rawHref: string): string | null {
    return this.core.parseOrbitLinkTargetJson(rawHref);
  }

  public extractInlineArtifactDirectivesJson(markdown: string): string {
    return this.core.extractInlineArtifactDirectivesJson(markdown);
  }

  /** Returns plain dispatch action slug (`send_idle` | `steer` | `enqueue_server` | `enqueue_local`). */
  public resolveComposerPromptDispatchJson(reqJson: string): string {
    return this.core.resolveComposerPromptDispatchJson(reqJson);
  }

  public sanitizeComposerDraftUtf8Json(rawText: string, maxBytes: number | null = null): string {
    return this.core.sanitizeComposerDraftUtf8Json(rawText, maxBytes);
  }

  public estimateContextWindowLabel(provider: string, modelId: string | null = null): string | null {
    return this.core.estimateContextWindowLabel(provider, modelId);
  }

  public validateGitBranchNameJson(raw: string): string {
    return this.core.validateGitBranchNameJson(raw);
  }

  public parseHunkHeaderJson(header: string): string | null {
    return this.core.parseHunkHeaderJson(header);
  }

  public normalizeAndValidatePatchPath(filePath: string): string {
    return this.core.normalizeAndValidatePatchPath(filePath);
  }

  public extractFileHunksJson(fileJson: string): string {
    return this.core.extractFileHunksJson(fileJson);
  }

  public buildSingleHunkPatch(filePath: string, hunkJson: string): string {
    return this.core.buildSingleHunkPatch(filePath, hunkJson);
  }

  public deriveDefaultPrTitle(branch: string | null = null, lastCommitSummary: string | null = null): string {
    return this.core.deriveDefaultPrTitle(branch, lastCommitSummary);
  }

  public parseBoardMarkdownJson(raw: string): string {
    return this.core.parseBoardMarkdownJson(raw);
  }

  public validateCronExprJson(expr: string): string {
    return this.core.validateCronExprJson(expr);
  }

  public describeCronExpr(expr: string): string | null {
    return this.core.describeCronExpr(expr);
  }

  public isMathCodeFenceLang(language: string, rawCode: string): boolean {
    return this.core.isMathCodeFenceLang(language, rawCode);
  }

  public preprocessMarkdownMath(markdown: string): string {
    return this.core.preprocessMarkdownMath(markdown);
  }

  public renderLatexToMathml(latex: string, displayBlock: boolean): string {
    return this.core.renderLatexToMathml(latex, displayBlock);
  }

  public latexToUnicodeFallbackJson(tex: string): string {
    return this.core.latexToUnicodeFallbackJson(tex);
  }
}
