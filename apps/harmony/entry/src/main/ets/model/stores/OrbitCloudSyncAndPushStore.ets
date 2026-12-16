/**
 * Cloud Sync (Orbit Cloud Sync Worker + D1 E2EE), Device Link QR, OAuth Web Flow,
 * HarmonyOS Push Kit registration, and remote daemon upgrade controller.
 *
 * Extracted from `OrbitHarmonyStore.ets` with:
 * - Strict `cloudSyncBusy` re-entrancy guards on async vault mutations.
 * - Parallel Push Kit host registration (`Promise.all`) merging into live synced IDs.
 * - Host eviction support (`evictHost`) to prevent ghost push state after unpairing.
 */

import { common } from '@kit.AbilityKit';
import { OrbitCoreBridge } from '../OrbitCoreBridge';
import {
  OrbitHapticPreset,
  checkHarmonyNotificationEnabled,
  publishOrbitDeepLinkNotification,
  registerHarmonyPushToken,
  requestHarmonyNotificationPermission,
  scanPairingQrCode
} from '../OrbitDeviceBridge';
import { orbitLogInfo, orbitLogWarn } from '../OrbitLogger';
import { clonePushPreferences, defaultPushPreferences } from '../OrbitNotificationEngine';
import { OrbitPreferencesStore } from '../OrbitPreferences';
import {
  CloudAuthFlowPollDto,
  CloudAuthFlowStartDto,
  CloudSyncResultDto,
  CloudSyncStatusDto,
  HostCardDto,
  PushPreferencesDto,
  PushPreferenceField,
  PushDevicesSnapshotDto,
  PushTestResultDto,
  UpdatePushPreferencesRequestDto,
  RegisterPushDeviceRequestDto,
  OrbitScopedActionOutcome
} from '../OrbitTypes';

export interface OrbitCloudSyncAndPushHost {
  getBridge(): OrbitCoreBridge | null;
  getPrefsStore(): OrbitPreferencesStore;
  getHosts(): HostCardDto[];
  getSelectedHostId(): string;
  getHostSelectionEpoch(): number;
  isFoldableDevice(): boolean;
  reloadFleet(): void;
  showToast(message: string, isError: boolean): void;
  showToastResource(res: Resource, isError: boolean, detail?: string): void;
  triggerHapticPreset(preset: OrbitHapticPreset): void;
  copyToClipboard(text: string, message?: string): void;
  onCloudSyncStatusChanged(status: CloudSyncStatusDto | null): void;
}

@ObservedV2
export class OrbitCloudSyncAndPushStore {
  @Trace public cloudSyncStatus: CloudSyncStatusDto | null = null;
  @Trace public cloudSyncBusy: boolean = false;
  @Trace public deviceLinkUri: string = '';
  @Trace public cloudAuthFlow: CloudAuthFlowStartDto | null = null;
  @Trace public pushToken: string = '';
  @Trace public pushStatusMessage: string = '';
  @Trace public pushSyncedHostIds: string[] = [];
  @Trace public notificationsEnabled: boolean = false;
  @Trace public pushPrefs: PushPreferencesDto = {
    enabled: true,
    notify_permission_required: true,
    notify_turn_completed: true,
    notify_agent_error: true,
    notify_goal_finished: true,
    notify_timer_fired: true,
    include_message_preview: false
  };

  public readonly pushPrefsByHost: Map<string, PushPreferencesDto> = new Map<string, PushPreferencesDto>();

  private readonly host: OrbitCloudSyncAndPushHost;

  constructor(host: OrbitCloudSyncAndPushHost) {
    this.host = host;
  }

  private applyCloudSyncStatus(status: CloudSyncStatusDto | null): void {
    this.cloudSyncStatus = status;
    this.host.onCloudSyncStatusChanged(status);
  }

  public hydratePushPreferencesFromStorage(): void {
    const persisted = this.host.getPrefsStore().getPushPreferencesMap();
    this.pushPrefsByHost.clear();
    const keys = Object.keys(persisted);
    for (let i = 0; i < keys.length; i += 1) {
      const k = keys[i];
      this.pushPrefsByHost.set(k, clonePushPreferences(persisted[k]));
    }
    this.pushPrefs = clonePushPreferences(this.getPushPreferencesForHost(this.host.getSelectedHostId()));
  }

  public getPushPreferencesForHost(hostId: string): PushPreferencesDto {
    const cleanHost = hostId.trim();
    if (cleanHost.length > 0) {
      const hostScoped = this.pushPrefsByHost.get(cleanHost);
      if (hostScoped !== undefined) {
        return hostScoped;
      }
    }
    const fallback = this.pushPrefsByHost.get('__default__');
    if (fallback !== undefined) {
      return fallback;
    }
    return defaultPushPreferences();
  }

  public syncPushPrefsForSelectedHost(hostId: string): void {
    const scopeKey = hostId.trim().length > 0 ? hostId.trim() : '__default__';
    const cached = this.pushPrefsByHost.get(scopeKey);
    if (cached !== undefined) {
      this.pushPrefs = clonePushPreferences(cached);
      return;
    }
    const persistedMap = this.host.getPrefsStore().getPushPreferencesMap();
    const persisted = persistedMap[scopeKey];
    if (persisted !== undefined) {
      const copy = clonePushPreferences(persisted);
      this.pushPrefsByHost.set(scopeKey, copy);
      this.pushPrefs = copy;
    }
  }

  public evictHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    this.pushPrefsByHost.delete(cleanHost);
    if (this.pushSyncedHostIds.indexOf(cleanHost) >= 0) {
      const next: string[] = [];
      for (let i = 0; i < this.pushSyncedHostIds.length; i += 1) {
        if (this.pushSyncedHostIds[i] !== cleanHost) {
          next.push(this.pushSyncedHostIds[i]);
        }
      }
      this.pushSyncedHostIds = next;
    }
  }

  // --- Cloud Sync (Orbit Cloud Sync E2EE) ---

  public refreshCloudSyncStatus(): void {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return;
    }
    try {
      this.applyCloudSyncStatus(JSON.parse(bridge.cloudSyncStatusJson()) as CloudSyncStatusDto);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncStatusJson failed', err as Object);
    }
  }

  public generateCloudSyncPassphrase(): string {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return '';
    }
    try {
      return bridge.cloudSyncGeneratePassphrase();
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncGeneratePassphrase failed', err as Object);
      return '';
    }
  }

  public cloudSyncSetServerUrl(serverUrl: string | null): boolean {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return false;
    }
    try {
      const clean = serverUrl !== null && serverUrl.trim().length > 0 ? serverUrl.trim() : null;
      this.applyCloudSyncStatus(JSON.parse(
        bridge.cloudSyncSetServerUrlJson(clean)
      ) as CloudSyncStatusDto);
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncSetServerUrlJson failed', err as Object);
      this.host.showToast((err as Error).message || 'Invalid Cloud Sync server URL', true);
      return false;
    }
  }

  public async cloudSyncUnlockWithPassphrase(passphrase: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const clean = passphrase.trim();
    if (bridge === null || clean.length === 0 || this.cloudSyncBusy) {
      return false;
    }
    this.cloudSyncBusy = true;
    try {
      const json = await bridge.cloudSyncUnlockWithPassphraseJson(clean);
      const res = JSON.parse(json) as CloudSyncResultDto;
      this.refreshCloudSyncStatus();
      this.host.reloadFleet();
      this.host.showToast(`Vault unlocked (rev ${res.vault_revision})`, false);
      this.host.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncUnlockWithPassphraseJson failed', err as Object);
      this.host.showToast((err as Error).message || 'Failed to unlock vault', true);
      return false;
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public async cloudSyncNow(): Promise<void> {
    const bridge = this.host.getBridge();
    if (bridge === null || this.cloudSyncBusy) {
      return;
    }
    this.cloudSyncBusy = true;
    try {
      const json = await bridge.cloudSyncNowJson();
      const res = JSON.parse(json) as CloudSyncResultDto;
      this.refreshCloudSyncStatus();
      this.host.reloadFleet();
      this.host.showToast(`Synced vault rev ${res.vault_revision}`, false);
      this.host.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncNowJson failed', err as Object);
      this.host.showToast((err as Error).message || 'Cloud sync failed', true);
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public cloudSyncSetAutoSync(enabled: boolean): void {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return;
    }
    try {
      this.applyCloudSyncStatus(JSON.parse(
        bridge.cloudSyncSetAutoSyncJson(enabled)
      ) as CloudSyncStatusDto);
      this.host.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncSetAutoSyncJson failed', err as Object);
      this.host.showToast((err as Error).message || 'Failed to update auto-sync', true);
    }
  }

  public cloudSyncDisconnect(clearLocalHosts: boolean): void {
    const bridge = this.host.getBridge();
    if (bridge === null || this.cloudSyncBusy) {
      return;
    }
    this.cloudSyncBusy = true;
    try {
      this.applyCloudSyncStatus(JSON.parse(
        bridge.cloudSyncLogoutJson(clearLocalHosts)
      ) as CloudSyncStatusDto);
      this.cloudAuthFlow = null;
      this.host.reloadFleet();
      this.host.showToast('Disconnected Cloud Sync', false);
      this.host.triggerHapticPreset('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncLogoutJson failed', err as Object);
      this.host.showToast((err as Error).message || 'Failed to disconnect', true);
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public exportCloudSyncDeviceLinkUri(): string {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return '';
    }
    try {
      const uri = bridge.cloudSyncExportDeviceLinkUri();
      this.deviceLinkUri = uri;
      return uri;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncExportDeviceLinkUri failed', err as Object);
      this.host.showToast((err as Error).message || 'Device Link QR unavailable', true);
      return '';
    }
  }

  public async importCloudSyncDeviceLinkUri(uri: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const clean = uri.trim();
    if (bridge === null || clean.length === 0 || this.cloudSyncBusy) {
      return false;
    }
    this.cloudSyncBusy = true;
    try {
      await bridge.cloudSyncImportDeviceLinkUriJson(clean);
      this.refreshCloudSyncStatus();
      this.host.reloadFleet();
      this.host.showToast('Device linked & vault synced', false);
      this.host.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncImportDeviceLinkUriJson failed', err as Object);
      this.host.showToast((err as Error).message || 'Device Link failed', true);
      return false;
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public scanDeviceLinkQr(context: common.Context | undefined): void {
    scanPairingQrCode(context).then((outcome): void => {
      if (outcome.cancelled) {
        return;
      }
      if (outcome.uri.length > 0) {
        void this.importCloudSyncDeviceLinkUri(outcome.uri);
      } else if (outcome.errorMessage.length > 0) {
        this.host.showToast(outcome.errorMessage, true);
      }
    }).catch((err: Object): void => {
      orbitLogWarn('OrbitStore', 'scanDeviceLinkQr failed', err);
    });
  }

  public async setCloudSyncUnlockMode(passphrase: string | null): Promise<boolean> {
    const bridge = this.host.getBridge();
    if (bridge === null || this.cloudSyncBusy) {
      return false;
    }
    this.cloudSyncBusy = true;
    try {
      const json = passphrase === null
        ? await bridge.cloudSyncSetManualPassphraseModeJson(false)
        : await bridge.cloudSyncEnableManualPassphraseJson(passphrase);
      this.applyCloudSyncStatus(JSON.parse(json) as CloudSyncStatusDto);
      this.host.showToast(
        passphrase !== null ? 'Manual passphrase required' : 'Zero-passphrase instant unlock enabled',
        false
      );
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'Failed to update cloud sync unlock mode', err as Object);
      this.host.showToast((err as Error).message || 'Failed to update unlock mode', true);
      return false;
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public async startCloudAuthFlow(
    provider: string,
    serverUrlOverride: string | null = null
  ): Promise<CloudAuthFlowStartDto | null> {
    const bridge = this.host.getBridge();
    if (bridge === null || this.cloudSyncBusy) {
      return null;
    }
    const cleanUrl = serverUrlOverride !== null && serverUrlOverride.trim().length > 0
      ? serverUrlOverride.trim()
      : null;
    this.cloudSyncBusy = true;
    try {
      const json = await bridge.cloudSyncStartAuthFlowJson(provider, cleanUrl);
      const started = JSON.parse(json) as CloudAuthFlowStartDto;
      this.cloudAuthFlow = started;
      return started;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncStartAuthFlowJson failed', err as Object);
      this.host.showToast((err as Error).message || 'Cloud sign-in unavailable', true);
      return null;
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public async pollCloudAuthFlow(serverUrlOverride: string | null = null): Promise<string> {
    const bridge = this.host.getBridge();
    if (bridge === null || this.cloudAuthFlow === null) {
      return 'idle';
    }
    const cleanUrl = serverUrlOverride !== null && serverUrlOverride.trim().length > 0
      ? serverUrlOverride.trim()
      : null;
    try {
      const json = await bridge.cloudSyncPollAuthFlowJson(
        this.cloudAuthFlow.flow_id,
        this.cloudAuthFlow.poll_secret,
        cleanUrl
      );
      const polled = JSON.parse(json) as CloudAuthFlowPollDto;
      if (polled.status === 'authorized') {
        const providerLabel = this.cloudAuthFlow.provider === 'google' ? 'Google' : 'GitHub';
        this.cloudAuthFlow = null;
        if (polled.sync_status !== undefined && polled.sync_status !== null) {
          this.applyCloudSyncStatus(polled.sync_status);
        } else {
          this.refreshCloudSyncStatus();
        }
        this.host.reloadFleet();
        this.host.showToast(`Signed in with ${providerLabel}`, false);
        this.host.triggerHapticPreset('success');
      } else if (polled.status === 'expired' || polled.status === 'denied') {
        this.cloudAuthFlow = null;
        this.host.showToast(polled.error || `Cloud sign-in ${polled.status}`, true);
      }
      return polled.status;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncPollAuthFlowJson failed', err as Object);
      return 'error';
    }
  }

  public cancelCloudAuthFlow(): void {
    this.cloudAuthFlow = null;
  }

  public async upgradeHostDaemon(hostId: string): Promise<void> {
    const bridge = this.host.getBridge();
    if (bridge === null || hostId.length === 0) {
      return;
    }
    try {
      this.host.showToast('Upgrading host daemon…', false);
      const summary = await bridge.upgradeHostDaemonOverWire(hostId, null);
      this.host.showToast(summary.length > 0 ? summary : 'Host daemon upgraded', false);
      this.host.reloadFleet();
      this.host.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'upgradeHostDaemonOverWire failed', err as Object);
      this.host.showToast((err as Error).message || 'Daemon upgrade failed', true);
    }
  }

  // --- HarmonyOS Push Kit Host Registration & Deep-Link Notifications ---

  public registerPushTokenSilently(): void {
    registerHarmonyPushToken().then((outcome): void => {
      if (outcome.token.length > 0) {
        this.pushToken = outcome.token;
        this.pushStatusMessage = 'Push Kit token ready';
        this.registerPushTokenInCore(outcome.token);
        void this.syncPushTokenToAllHosts(false);
      } else {
        this.pushStatusMessage = outcome.errorMessage;
      }
    }).catch((err: Object): void => {
      orbitLogWarn('OrbitStore', 'registerPushTokenSilently failed', err);
    });
  }

  private registerPushTokenInCore(token: string): void {
    const bridge = this.host.getBridge();
    if (bridge === null || token.trim().length === 0) {
      return;
    }
    try {
      bridge.registerPushTokenJson('harmony_push_kit', token.trim());
    } catch (err) {
      orbitLogWarn('OrbitStore', 'registerPushTokenJson failed', err as Object);
    }
  }

  public async syncPushTokenToAllHosts(force: boolean = false): Promise<void> {
    const bridge = this.host.getBridge();
    const token = this.pushToken.trim();
    if (bridge === null || token.length === 0) {
      return;
    }
    const deviceId = this.host.getPrefsStore().getOrCreateDeviceId();
    const req: RegisterPushDeviceRequestDto = {
      device_id: deviceId,
      platform: 'harmony_push_kit',
      device_name: this.host.isFoldableDevice() ? 'HarmonyOS Foldable' : 'HarmonyOS Device',
      device_token: token,
      live_activity_token: null,
      sandbox: false
    };
    const reqJson = JSON.stringify(req);
    const hosts = this.host.getHosts();
    const targets: string[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      const hostSummary = hosts[i];
      const online =
        hostSummary.connection_state === 'online_direct' ||
        hostSummary.connection_state === 'online_relay';
      if (!online) {
        continue;
      }
      if (!force && this.pushSyncedHostIds.indexOf(hostSummary.host_id) >= 0) {
        continue;
      }
      targets.push(hostSummary.host_id);
    }
    if (targets.length === 0) {
      return;
    }
    const tasks: Promise<string | null>[] = [];
    for (let i = 0; i < targets.length; i += 1) {
      const hid = targets[i];
      tasks.push(
        bridge.registerPushDeviceJson(hid, reqJson).then((): string | null => hid).catch((err: Object): string | null => {
          orbitLogWarn('OrbitStore', `registerPushDeviceJson failed for ${hid}`, err);
          return null;
        })
      );
    }
    const results = await Promise.all<string | null>(tasks);
    const merged: string[] = force ? [] : this.pushSyncedHostIds.slice();
    let syncedCount = 0;
    for (let i = 0; i < results.length; i += 1) {
      const hid = results[i];
      if (hid !== null) {
        if (merged.indexOf(hid) < 0) {
          merged.push(hid);
        }
        syncedCount += 1;
      }
    }
    this.pushSyncedHostIds = merged;
    if (syncedCount > 0) {
      this.pushStatusMessage = `Synced to ${merged.length} host${merged.length === 1 ? '' : 's'}`;
      orbitLogInfo('OrbitStore', `Registered HarmonyOS Push Kit token on ${syncedCount} host(s)`);
    }
  }

  private savePushPreferences(hostId: string, preferences: PushPreferencesDto): void {
    const scopeKey = hostId.length > 0 ? hostId : '__default__';
    const copy = clonePushPreferences(preferences);
    this.pushPrefsByHost.set(scopeKey, copy);
    this.host.getPrefsStore().savePushPreferencesForHost(scopeKey, copy);
    if (this.host.getSelectedHostId() === hostId) {
      this.pushPrefs = copy;
    }
  }

  public async loadPushPreferencesScoped(hostId: string): Promise<OrbitScopedActionOutcome<PushPreferencesDto>> {
    const bridge = this.host.getBridge();
    if (bridge === null || hostId.length === 0) {
      return { ok: true, data: clonePushPreferences(this.getPushPreferencesForHost(hostId)), errorDetail: '' };
    }
    try {
      const raw = await bridge.listPushDevicesJson(hostId);
      const prefs = (JSON.parse(raw) as PushDevicesSnapshotDto).preferences;
      this.savePushPreferences(hostId, prefs);
      return { ok: true, data: clonePushPreferences(prefs), errorDetail: '' };
    } catch (err) {
      return { ok: false, data: null, errorDetail: (err as Error).message };
    }
  }

  private setPushPreference(prefs: PushPreferencesDto, field: PushPreferenceField, value: boolean): void {
    switch (field) {
      case 'enabled': prefs.enabled = value; break;
      case 'permissions': prefs.notify_permission_required = value; break;
      case 'turns': prefs.notify_turn_completed = value; break;
      case 'errors': prefs.notify_agent_error = value; break;
      case 'goals': prefs.notify_goal_finished = value; break;
      case 'timers': prefs.notify_timer_fired = value; break;
      case 'preview': prefs.include_message_preview = value; break;
    }
  }

  public async updatePushPreferences(
    hostId: string,
    field: PushPreferenceField,
    value: boolean
  ): Promise<OrbitScopedActionOutcome<PushPreferencesDto>> {
    const bridge = this.host.getBridge();
    if (hostId.length === 0) {
      const prefs = clonePushPreferences(this.getPushPreferencesForHost(hostId));
      this.setPushPreference(prefs, field, value);
      this.savePushPreferences(hostId, prefs);
      return { ok: true, data: prefs, errorDetail: '' };
    }
    if (bridge === null) {
      return { ok: false, data: null, errorDetail: 'Connect a host first' };
    }
    try {
      // The daemon replaces the full preference record, including fields absent from this page.
      const current = JSON.parse(await bridge.listPushDevicesJson(hostId)) as PushDevicesSnapshotDto;
      this.setPushPreference(current.preferences, field, value);
      const req: UpdatePushPreferencesRequestDto = {
        preferences: current.preferences,
        keep_existing_gateway_token: true
      };
      const updated = JSON.parse(
        await bridge.updatePushPreferencesJson(hostId, JSON.stringify(req))
      ) as PushDevicesSnapshotDto;
      this.savePushPreferences(hostId, updated.preferences);
      return { ok: true, data: clonePushPreferences(updated.preferences), errorDetail: '' };
    } catch (err) {
      return { ok: false, data: null, errorDetail: (err as Error).message || 'Failed to update push preferences' };
    }
  }

  public async sendTestPushNotificationScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Connect a host first' };
    }
    try {
      const deviceId = this.host.getPrefsStore().getOrCreateDeviceId();
      const result = JSON.parse(await bridge.testPushNotificationJson(cleanHost, deviceId)) as PushTestResultDto;
      return result.delivered > 0
        ? { ok: true, data: true, errorDetail: '' }
        : { ok: false, data: null, errorDetail: result.detail };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'testPushNotificationJson failed', err as Object);
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Test push failed'
      };
    }
  }

  public async probeNotificationPermission(): Promise<void> {
    this.notificationsEnabled = await checkHarmonyNotificationEnabled();
  }

  public async requestNotificationPermission(context: common.Context | undefined): Promise<void> {
    this.notificationsEnabled = await requestHarmonyNotificationPermission(context);
  }

  public async configurePushAndNotifications(context: common.Context | undefined): Promise<void> {
    const notifOk = await requestHarmonyNotificationPermission(context);
    this.notificationsEnabled = notifOk;
    const outcome = await registerHarmonyPushToken();
    if (outcome.token.length > 0) {
      this.pushToken = outcome.token;
      this.registerPushTokenInCore(outcome.token);
      await this.syncPushTokenToAllHosts(true);
      this.pushStatusMessage = this.pushSyncedHostIds.length > 0
        ? `Registered on ${this.pushSyncedHostIds.length} host(s)`
        : 'Push Kit token registered';
    } else {
      this.pushStatusMessage = outcome.errorMessage;
    }
    if (notifOk && outcome.token.length > 0) {
      this.host.showToast('Push Kit synced & notifications ready', false);
    } else if (notifOk) {
      this.host.showToast(
        outcome.errorMessage.length > 0
          ? `Notifications enabled · ${outcome.errorMessage}`
          : 'Notifications enabled',
        false
      );
    } else if (outcome.token.length > 0) {
      this.host.showToast('Push Kit synced · enable notifications in Settings', false);
    } else {
      this.host.showToast(outcome.errorMessage || 'Notifications unavailable', true);
    }
    this.host.triggerHapticPreset('success');
  }

  public async notifyDeepLinkForActiveSession(
    context: common.Context | undefined,
    title: string,
    body: string,
    selectedAgentId: string
  ): Promise<void> {
    const selectedHostId = this.host.getSelectedHostId();
    if (selectedHostId.length === 0) {
      return;
    }
    const ok = await publishOrbitDeepLinkNotification(
      context,
      Math.floor(Date.now() % 1000000),
      title,
      body,
      selectedHostId,
      selectedAgentId
    );
    if (ok) {
      this.host.showToast('Notification dispatched', false);
    }
  }
}
