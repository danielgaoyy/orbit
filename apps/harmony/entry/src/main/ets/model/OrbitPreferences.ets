import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { orbitLogWarn } from './OrbitLogger';
import {
  ORBIT_SIDE_PANEL_STORAGE_KEY,
  OrbitSidePanelStorage
} from './stores/OrbitSidePanelStore';
import { OrbitShellWidthStorage } from './stores/OrbitShellStore';
import {
  PushPreferencesDto,
  StepDisplayMode,
  normalizeStepDisplayMode
} from './OrbitTypes';
import { orbitNormalizeThemeMode } from './OrbitWindowTheme';

const PREFS_NAME: string = 'orbit_harmony_prefs';
const KEY_THEME_MODE: string = 'orbit.harmony.v2.theme_mode';
const KEY_APP_LANGUAGE: string = 'orbit.harmony.v2.app_language';
const KEY_ACTIVE_TURN_SEND_BEHAVIOR: string = 'orbit.harmony.v2.active_turn_send_behavior';
const KEY_ENTER_TO_SEND: string = 'orbit.harmony.v2.enter_to_send';
const KEY_STEP_DISPLAY_MODE: string = 'orbit.harmony.v2.step_display_mode';
const KEY_PINNED_THREADS: string = 'orbit.harmony.v2.pinned_threads_json';
const KEY_MIGRATED_THREAD_PREFS_V1: string = 'orbit.harmony.v2.migrated_thread_prefs';
const KEY_DRAFT_PREFS: string = 'orbit.harmony.v2.draft_prefs';
const KEY_DEVICE_ID: string = 'orbit.harmony.v2.device_id';
const KEY_PRIMARY_ROUTER_HOST: string = 'orbit.harmony.v2.primary_router_host_id';
const KEY_DISMISSED_GOAL_IDS: string = 'orbit.dismissedGoalIds.v1';
const MAX_PERSISTED_DISMISSED_GOALS: number = 64;
const KEY_SIDEBAR_WIDTH_VP: string = 'orbit.harmony.v2.sidebar_width_vp';
const KEY_SIDE_PANEL_WIDTH_VP: string = 'orbit.harmony.v2.panel_width_vp';
const KEY_PUSH_PREFS_BY_HOST: string = 'orbit.harmony.v2.push_prefs_by_host_json';
const KEY_PA_LAST_VISIT_MAP: string = 'orbit.harmony.v2.pa_last_visit_map_json';
const KEY_HOST_DEFAULT_AGENT_PREFS: string = 'orbit.harmony.v2.host_default_agent_prefs_json';
const KEY_DEFAULT_PERMISSION_MODE: string = 'orbit.harmony.v2.default_permission_mode';
const KEY_DEFAULT_PERMISSION_MODE_UPDATED_AT_MS: string = 'orbit.harmony.v2.default_permission_mode_updated_at_ms';
const UNSET_STRING_SENTINEL: string = '\u0000__orbit_unset__\u0000';

export interface OrbitHostDefaultAgentPrefs {
  provider: string;
  model: string;
  effort: string;
}

export interface OrbitKeyValuePrefsBackend {
  getStringSync(key: string, defaultValue: string): string;
  putStringSync(key: string, value: string): void;
  flushAsync(): Promise<void>;
}

export interface OrbitDraftPrefs {
  provider: string;
  model: string;
  effort: string;
  permissionMode: string;
  sidebarProjectSort: string;
  sidebarThreadFilter: string;
}

function generateAnonymousDeviceId(): string {
  const bytes = new Uint8Array(12);
  let filled = false;
  try {
    if (canIUse('SystemCapability.Security.CryptoFramework.Rand')) {
      // @SuppressWarnings syscap
      const rand = cryptoFramework.createRandom();
      // @SuppressWarnings syscap
      const blob = rand.generateRandomSync(12);
      if (blob.data.length === 12) {
        for (let i = 0; i < 12; i++) {
          bytes[i] = blob.data[i];
        }
        filled = true;
      }
    }
  } catch (_err) {
    filled = false;
  }
  if (!filled) {
    for (let i = 0; i < 12; i++) {
      bytes[i] = Math.floor(Math.random() * 256) & 0xFF;
    }
  }
  let hex = '';
  for (let i = 0; i < bytes.length; i++) {
    hex += bytes[i].toString(16).padStart(2, '0');
  }
  return `ohos-${hex}`;
}

export class OrbitPreferencesStore implements OrbitSidePanelStorage, OrbitShellWidthStorage {
  private prefs: preferences.Preferences | null = null;
  private testBackend: OrbitKeyValuePrefsBackend | null = null;
  private flushScheduled: boolean = false;
  private hasUnflushedWrite: boolean = false;
  private flushGen: number = 0;
  private pendingFlushLabels: string[] = [];
  private pendingFlushFailureCallbacks: Array<() => void> = [];
  private cachedPushPrefsMap: Record<string, PushPreferencesDto> | null = null;
  private cachedPaLastVisitMap: Record<string, number> | null = null;
  private cachedHostDefaultAgentPrefsMap: Record<string, OrbitHostDefaultAgentPrefs> | null = null;

  private clearInMemoryMapCaches(): void {
    this.cachedPushPrefsMap = null;
    this.cachedPaLastVisitMap = null;
    this.cachedHostDefaultAgentPrefsMap = null;
  }

  public init(context: common.Context): void {
    if (this.prefs !== null) {
      return;
    }
    try {
      this.prefs = preferences.getPreferencesSync(context, { name: PREFS_NAME });
      this.hasUnflushedWrite = false;
      this.clearInMemoryMapCaches();
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to initialize preferences', err as Object);
    }
  }

  public bindTestBackend(backend: OrbitKeyValuePrefsBackend | null): void {
    this.testBackend = backend;
    this.clearInMemoryMapCaches();
  }

  public flushNow(): void {
    if (this.flushScheduled) {
      this.executePendingPrefsFlush();
    }
  }

  private hasStorage(): boolean {
    return this.testBackend !== null || this.prefs !== null;
  }

  private flushTestBackend(label: string): void {
    if (this.testBackend === null) {
      return;
    }
    this.testBackend.flushAsync().catch((err: Object): void => {
      orbitLogWarn('OrbitPrefs', `Failed to flush ${label}`, err);
    });
  }

  private schedulePrefsFlush(label: string, onAsyncFailure?: () => void): void {
    if (this.pendingFlushLabels.indexOf(label) < 0) {
      this.pendingFlushLabels.push(label);
    }
    if (onAsyncFailure !== undefined) {
      this.pendingFlushFailureCallbacks.push(onAsyncFailure);
    }
    if (!this.flushScheduled) {
      this.flushScheduled = true;
      Promise.resolve().then((): void => {
        this.executePendingPrefsFlush();
      });
    }
  }

  private executePendingPrefsFlush(): void {
    this.flushScheduled = false;
    const callbacks = this.pendingFlushFailureCallbacks;
    const labels = this.pendingFlushLabels;
    this.pendingFlushFailureCallbacks = [];
    this.pendingFlushLabels = [];
    if (this.prefs === null) {
      for (let i = 0; i < callbacks.length; i++) {
        callbacks[i]();
      }
      return;
    }
    this.flushGen += 1;
    const myGen = this.flushGen;
    const summary = labels.length > 0 ? labels.join(', ') : 'preferences';
    try {
      this.prefs.flush()
        .then((): void => {
          if (myGen === this.flushGen && !this.flushScheduled) {
            this.hasUnflushedWrite = false;
          }
        })
        .catch((err: Object): void => {
          this.hasUnflushedWrite = true;
          orbitLogWarn('OrbitPrefs', `Failed to flush ${summary}`, err);
          for (let i = 0; i < callbacks.length; i++) {
            callbacks[i]();
          }
        });
    } catch (err) {
      this.hasUnflushedWrite = true;
      orbitLogWarn('OrbitPrefs', `Failed to flush ${summary}`, err as Object);
      for (let i = 0; i < callbacks.length; i++) {
        callbacks[i]();
      }
    }
  }

  private readStringSync(key: string, defaultValue: string): string {
    if (this.testBackend !== null) {
      return this.testBackend.getStringSync(key, defaultValue);
    }
    if (this.prefs === null) {
      return defaultValue;
    }
    try {
      const raw = this.prefs.getSync(key, defaultValue);
      return typeof raw === 'string' ? raw : defaultValue;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', `Failed to read ${key}`, err as Object);
      return defaultValue;
    }
  }

  private putStringIfChangedNoFlush(key: string, value: string, label: string): boolean {
    if (this.testBackend !== null) {
      const existing = this.testBackend.getStringSync(key, UNSET_STRING_SENTINEL);
      if (existing === value) {
        return false;
      }
      this.testBackend.putStringSync(key, value);
      return true;
    }
    if (this.prefs === null) {
      return false;
    }
    try {
      const existing = this.prefs.getSync(key, UNSET_STRING_SENTINEL);
      if (typeof existing === 'string' && existing === value) {
        return this.hasUnflushedWrite;
      }
      this.prefs.putSync(key, value);
      this.hasUnflushedWrite = true;
      return true;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', `Failed to save ${label}`, err as Object);
      return false;
    }
  }

  private writeStringSync(key: string, value: string, label: string): void {
    if (!this.putStringIfChangedNoFlush(key, value, label)) {
      return;
    }
    if (this.testBackend !== null) {
      this.flushTestBackend(label);
    } else {
      this.schedulePrefsFlush(label);
    }
  }

  private writePrefsOnlyStringSync(key: string, value: string, label: string): void {
    if (this.prefs === null) {
      return;
    }
    try {
      const existing = this.prefs.getSync(key, UNSET_STRING_SENTINEL);
      if (typeof existing === 'string' && existing === value) {
        if (this.hasUnflushedWrite) {
          this.schedulePrefsFlush(label);
        }
        return;
      }
      this.prefs.putSync(key, value);
      this.hasUnflushedWrite = true;
      this.schedulePrefsFlush(label);
    } catch (err) {
      orbitLogWarn('OrbitPrefs', `Failed to save ${label}`, err as Object);
    }
  }

  private writePrefsOnlyPositiveNumberSync(key: string, roundedValue: number, label: string): void {
    if (this.prefs === null) {
      return;
    }
    try {
      const existing = this.prefs.getSync(key, -1);
      if (typeof existing === 'number' && existing === roundedValue) {
        if (this.hasUnflushedWrite) {
          this.schedulePrefsFlush(label);
        }
        return;
      }
      this.prefs.putSync(key, roundedValue);
      this.hasUnflushedWrite = true;
      this.schedulePrefsFlush(label);
    } catch (err) {
      orbitLogWarn('OrbitPrefs', `Failed to save ${label}`, err as Object);
    }
  }

  public getOrCreateDeviceId(): string {
    if (this.prefs !== null) {
      try {
        const stored = this.prefs.getSync(KEY_DEVICE_ID, '') as string;
        if (typeof stored === 'string' && stored.trim().length > 0) {
          return stored.trim();
        }
        const fresh = generateAnonymousDeviceId();
        this.prefs.putSync(KEY_DEVICE_ID, fresh);
        this.hasUnflushedWrite = true;
        this.schedulePrefsFlush('device id');
        return fresh;
      } catch (err) {
        orbitLogWarn('OrbitPrefs', 'Failed to read/write device id', err as Object);
      }
    }
    return generateAnonymousDeviceId();
  }

  public getPrimaryRouterHostId(): string {
    if (this.prefs === null) {
      return '';
    }
    try {
      const stored = this.prefs.getSync(KEY_PRIMARY_ROUTER_HOST, '') as string;
      return typeof stored === 'string' ? stored.trim() : '';
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read primary router host', err as Object);
      return '';
    }
  }

  public setPrimaryRouterHostId(hostId: string): void {
    this.writePrefsOnlyStringSync(KEY_PRIMARY_ROUTER_HOST, hostId.trim(), 'primary router host');
  }

  public getPushPreferencesMap(): Record<string, PushPreferencesDto> {
    if (this.prefs === null) {
      return {};
    }
    if (this.cachedPushPrefsMap !== null) {
      return this.cachedPushPrefsMap;
    }
    try {
      const raw = this.prefs.getSync(KEY_PUSH_PREFS_BY_HOST, '') as string;
      if (typeof raw !== 'string' || raw.trim().length === 0) {
        this.cachedPushPrefsMap = {};
        return this.cachedPushPrefsMap;
      }
      const parsed = JSON.parse(raw) as Record<string, PushPreferencesDto>;
      this.cachedPushPrefsMap = parsed !== null && typeof parsed === 'object' ? parsed : {};
      return this.cachedPushPrefsMap;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read push preferences map', err as Object);
      return {};
    }
  }

  public savePushPreferencesForHost(hostId: string, nextPrefs: PushPreferencesDto): void {
    const scopeKey = hostId.trim().length > 0 ? hostId.trim() : '__default__';
    if (this.prefs === null) {
      return;
    }
    try {
      const map = this.getPushPreferencesMap();
      map[scopeKey] = {
        enabled: nextPrefs.enabled === true,
        notify_permission_required: nextPrefs.notify_permission_required === true,
        notify_turn_completed: nextPrefs.notify_turn_completed === true,
        notify_agent_error: nextPrefs.notify_agent_error === true,
        notify_goal_finished: nextPrefs.notify_goal_finished === true,
        notify_timer_fired: nextPrefs.notify_timer_fired === true,
        include_message_preview: nextPrefs.include_message_preview === true
      };
      this.cachedPushPrefsMap = map;
      this.writePrefsOnlyStringSync(KEY_PUSH_PREFS_BY_HOST, JSON.stringify(map), 'push preferences map');
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to save push preferences map', err as Object);
    }
  }

  public getPersonalAgentLastVisitMap(): Record<string, number> {
    if (this.prefs === null) {
      return {};
    }
    if (this.cachedPaLastVisitMap !== null) {
      return this.cachedPaLastVisitMap;
    }
    try {
      const raw = this.prefs.getSync(KEY_PA_LAST_VISIT_MAP, '') as string;
      if (typeof raw !== 'string' || raw.trim().length === 0) {
        this.cachedPaLastVisitMap = {};
        return this.cachedPaLastVisitMap;
      }
      const parsed = JSON.parse(raw) as Record<string, number>;
      this.cachedPaLastVisitMap = parsed !== null && typeof parsed === 'object' ? parsed : {};
      return this.cachedPaLastVisitMap;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read PA last-visit map', err as Object);
      return {};
    }
  }

  public getPersonalAgentLastVisitMs(hostId: string, agentId: string): number {
    const h = hostId.trim();
    const a = agentId.trim();
    if (h.length === 0 || a.length === 0) {
      return 0;
    }
    const map = this.getPersonalAgentLastVisitMap();
    const val = map[`${h}::${a}`];
    return typeof val === 'number' && Number.isFinite(val) && val > 0 ? val : 0;
  }

  public setPersonalAgentLastVisitMs(hostId: string, agentId: string, tsMs: number): void {
    const h = hostId.trim();
    const a = agentId.trim();
    if (h.length === 0 || a.length === 0 || !Number.isFinite(tsMs) || tsMs <= 0) {
      return;
    }
    if (this.prefs === null) {
      return;
    }
    try {
      const map = this.getPersonalAgentLastVisitMap();
      const stamped = Math.floor(tsMs);
      const compositeKey = `${h}::${a}`;
      if (map[compositeKey] === stamped && !this.hasUnflushedWrite) {
        return;
      }
      map[compositeKey] = stamped;
      this.cachedPaLastVisitMap = map;
      this.writePrefsOnlyStringSync(KEY_PA_LAST_VISIT_MAP, JSON.stringify(map), 'PA last-visit map');
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to save PA last-visit map', err as Object);
    }
  }

  public getThemeMode(): string {
    if (this.prefs === null) {
      return 'system';
    }
    try {
      const raw = this.prefs.getSync(KEY_THEME_MODE, 'system');
      if (typeof raw === 'string') {
        const normalized = orbitNormalizeThemeMode(raw);
        if (normalized !== raw) {
          this.setThemeMode(normalized);
        }
        return normalized;
      }
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read theme mode', err as Object);
    }
    return 'system';
  }

  public setThemeMode(mode: string): void {
    const normalized = orbitNormalizeThemeMode(mode);
    this.writePrefsOnlyStringSync(KEY_THEME_MODE, normalized, 'theme mode');
  }

  public getAppLanguage(): string {
    if (this.prefs === null) {
      return 'system';
    }
    try {
      const raw = this.prefs.getSync(KEY_APP_LANGUAGE, 'system');
      if (raw === 'en' || raw === 'zh_CN' || raw === 'ja_JP' || raw === 'system') {
        return raw;
      }
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read app language', err as Object);
    }
    return 'system';
  }

  public setAppLanguage(lang: string): void {
    const normalized = (lang === 'en' || lang === 'zh_CN' || lang === 'ja_JP') ? lang : 'system';
    this.writePrefsOnlyStringSync(KEY_APP_LANGUAGE, normalized, 'app language');
  }

  public getSavedThemeMode(): string | null {
    if (this.prefs === null) {
      return null;
    }
    try {
      const raw = this.prefs.getSync(KEY_THEME_MODE, '');
      if (typeof raw === 'string' && raw.length > 0) {
        return orbitNormalizeThemeMode(raw);
      }
    } catch (_err) {
      // ignore
    }
    return null;
  }

  public getSavedAppLanguage(): string | null {
    if (this.prefs === null) {
      return null;
    }
    try {
      const raw = this.prefs.getSync(KEY_APP_LANGUAGE, '');
      if (raw === 'en' || raw === 'zh_CN' || raw === 'ja_JP' || raw === 'system') {
        return raw;
      }
    } catch (_err) {
      // ignore
    }
    return null;
  }

  public getSavedActiveTurnSendBehavior(): 'queue' | 'steer' | null {
    if (this.prefs === null) {
      return null;
    }
    try {
      const raw = this.prefs.getSync(KEY_ACTIVE_TURN_SEND_BEHAVIOR, '');
      if (typeof raw === 'string' && raw.length > 0) {
        return raw === 'steer' ? 'steer' : 'queue';
      }
    } catch (_err) {
      // ignore
    }
    return null;
  }

  public getActiveTurnSendBehavior(): 'queue' | 'steer' {
    if (this.prefs === null) {
      return 'queue';
    }
    try {
      const raw = this.prefs.getSync(KEY_ACTIVE_TURN_SEND_BEHAVIOR, 'queue');
      if (raw === 'steer') {
        return 'steer';
      }
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read active turn send behavior', err as Object);
    }
    return 'queue';
  }

  public setActiveTurnSendBehavior(behavior: string): void {
    const normalized = behavior === 'steer' ? 'steer' : 'queue';
    this.writePrefsOnlyStringSync(KEY_ACTIVE_TURN_SEND_BEHAVIOR, normalized, 'active turn send behavior');
  }

  public getEnterToSend(): boolean {
    if (this.prefs === null) {
      return true;
    }
    try {
      const raw = this.prefs.getSync(KEY_ENTER_TO_SEND, 'true');
      return raw !== 'false';
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read enter_to_send preference', err as Object);
    }
    return true;
  }

  public setEnterToSend(enabled: boolean): void {
    this.writePrefsOnlyStringSync(KEY_ENTER_TO_SEND, enabled ? 'true' : 'false', 'enter to send');
  }

  public getSavedStepDisplayMode(): StepDisplayMode | null {
    if (this.prefs === null) {
      return null;
    }
    try {
      const raw = this.prefs.getSync(KEY_STEP_DISPLAY_MODE, '');
      if (typeof raw === 'string' && raw.length > 0) {
        return normalizeStepDisplayMode(raw);
      }
    } catch (_err) {
      // ignore
    }
    return null;
  }

  public getStepDisplayMode(): StepDisplayMode {
    const saved = this.getSavedStepDisplayMode();
    return saved !== null ? saved : 'expand_active';
  }

  public setStepDisplayMode(mode: StepDisplayMode): void {
    const normalized = normalizeStepDisplayMode(mode) ?? 'expand_active';
    this.writePrefsOnlyStringSync(KEY_STEP_DISPLAY_MODE, normalized, 'step display mode');
  }

  public getDefaultPermissionMode(): string {
    if (!this.hasStorage()) {
      return '';
    }
    const raw = this.readStringSync(KEY_DEFAULT_PERMISSION_MODE, '').trim().toLowerCase();
    if (raw === 'default' || raw === 'auto' || raw === 'accept_edits' || raw === 'full_access') {
      return raw;
    }
    return '';
  }

  public getDefaultPermissionModeUpdatedAtMs(): number {
    if (!this.hasStorage()) {
      return 0;
    }
    const raw = this.readStringSync(KEY_DEFAULT_PERMISSION_MODE_UPDATED_AT_MS, '').trim();
    if (raw.length === 0) {
      return 0;
    }
    const parsed = Number(raw);
    return Number.isFinite(parsed) && parsed > 0 ? Math.floor(parsed) : 0;
  }

  public saveDefaultPermissionMode(mode: string, updatedAtMs: number): void {
    if (!this.hasStorage()) {
      return;
    }
    const clean = mode.trim().toLowerCase();
    if (clean !== 'default' && clean !== 'auto' && clean !== 'accept_edits' && clean !== 'full_access') {
      return;
    }
    let needsFlush = this.putStringIfChangedNoFlush(
      KEY_DEFAULT_PERMISSION_MODE,
      clean,
      'default permission mode'
    );
    if (Number.isFinite(updatedAtMs) && updatedAtMs > 0) {
      if (this.putStringIfChangedNoFlush(
        KEY_DEFAULT_PERMISSION_MODE_UPDATED_AT_MS,
        String(Math.floor(updatedAtMs)),
        'default permission mode timestamp'
      )) {
        needsFlush = true;
      }
    }
    if (needsFlush) {
      if (this.testBackend !== null) {
        this.flushTestBackend('default permission mode');
      } else {
        this.schedulePrefsFlush('default permission mode');
      }
    }
  }

  public loadDismissedGoalIds(): string[] {
    if (this.prefs === null) {
      return [];
    }
    try {
      const stored = this.prefs.getSync(KEY_DISMISSED_GOAL_IDS, '');
      if (typeof stored === 'string' && stored.length > 0) {
        return this.parseStringArray(stored).slice(-MAX_PERSISTED_DISMISSED_GOALS);
      }
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read dismissed goal IDs', err as Object);
    }
    return [];
  }

  public saveDismissedGoalIds(ids: string[]): void {
    if (this.prefs === null) {
      return;
    }
    try {
      const bounded = ids.length > MAX_PERSISTED_DISMISSED_GOALS
        ? ids.slice(ids.length - MAX_PERSISTED_DISMISSED_GOALS)
        : ids;
      this.writePrefsOnlyStringSync(KEY_DISMISSED_GOAL_IDS, JSON.stringify(bounded), 'dismissed goal IDs');
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to save dismissed goal IDs', err as Object);
    }
  }
  public hasMigratedThreadPrefsV1(): boolean {
    if (this.prefs === null) {
      return false;
    }
    try {
      return this.prefs.getSync(KEY_MIGRATED_THREAD_PREFS_V1, false) === true;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read thread prefs migration flag', err as Object);
      return false;
    }
  }

  public markMigratedThreadPrefsV1(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      let changed = false;
      if (this.prefs.getSync(KEY_MIGRATED_THREAD_PREFS_V1, false) !== true) {
        this.prefs.putSync(KEY_MIGRATED_THREAD_PREFS_V1, true);
        changed = true;
      }
      const existingPinned = this.prefs.getSync(KEY_PINNED_THREADS, UNSET_STRING_SENTINEL);
      if (typeof existingPinned !== 'string' || existingPinned !== '') {
        this.prefs.putSync(KEY_PINNED_THREADS, '');
        changed = true;
      }
      if (changed) {
        this.hasUnflushedWrite = true;
        this.schedulePrefsFlush('thread prefs migration flag');
      } else if (this.hasUnflushedWrite) {
        this.schedulePrefsFlush('thread prefs migration flag');
      }
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to mark thread prefs migrated', err as Object);
    }
  }

  public loadPinnedThreads(legacyFilePath: string): string[] {
    if (this.prefs !== null) {
      try {
        const stored = this.prefs.getSync(KEY_PINNED_THREADS, '');
        if (typeof stored === 'string' && stored.length > 0) {
          return this.parseStringArray(stored);
        }
      } catch (err) {
        orbitLogWarn('OrbitPrefs', 'Failed to read pinned threads from preferences', err as Object);
      }
    }

    if (legacyFilePath.length > 0) {
      try {
        if (fileIo.accessSync(legacyFilePath)) {
          const text = fileIo.readTextSync(legacyFilePath);
          const migrated = this.parseStringArray(text);
          if (migrated.length > 0) {
            this.savePinnedThreads(migrated);
          }
          return migrated;
        }
      } catch (err) {
        orbitLogWarn('OrbitPrefs', 'Failed to migrate legacy pinned threads', err as Object);
      }
    }
    return [];
  }

  public savePinnedThreads(keys: string[]): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.writePrefsOnlyStringSync(KEY_PINNED_THREADS, JSON.stringify(keys), 'pinned threads');
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to save pinned threads', err as Object);
    }
  }

  public loadDraftPrefs(legacyFilePath: string): OrbitDraftPrefs | null {
    if (this.hasStorage()) {
      try {
        const stored = this.readStringSync(KEY_DRAFT_PREFS, '');
        if (stored.length > 0) {
          return this.parseDraftPrefsText(stored);
        }
      } catch (err) {
        orbitLogWarn('OrbitPrefs', 'Failed to read draft prefs from preferences', err as Object);
      }
    }

    if (legacyFilePath.length > 0) {
      try {
        if (fileIo.accessSync(legacyFilePath)) {
          const raw = fileIo.readTextSync(legacyFilePath);
          const migrated = this.parseDraftPrefsText(raw);
          if (migrated !== null) {
            this.saveDraftPrefs(migrated);
          }
          return migrated;
        }
      } catch (err) {
        orbitLogWarn('OrbitPrefs', 'Failed to migrate legacy draft prefs', err as Object);
      }
    }
    return null;
  }

  public saveDraftPrefs(draft: OrbitDraftPrefs): void {
    if (!this.hasStorage()) {
      return;
    }
    try {
      const payload = [
        `provider=${draft.provider}`,
        `model=${draft.model}`,
        `effort=${draft.effort}`,
        `permissionMode=${draft.permissionMode}`,
        `sidebarProjectSort=${draft.sidebarProjectSort}`,
        `sidebarThreadFilter=${draft.sidebarThreadFilter}`
      ].join('\n');
      this.writeStringSync(KEY_DRAFT_PREFS, payload, 'draft prefs');
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to save draft prefs', err as Object);
    }
  }

  public getHostDefaultAgentPrefsMap(): Record<string, OrbitHostDefaultAgentPrefs> {
    if (!this.hasStorage()) {
      return {};
    }
    if (this.cachedHostDefaultAgentPrefsMap !== null) {
      return this.cachedHostDefaultAgentPrefsMap;
    }
    try {
      const raw = this.readStringSync(KEY_HOST_DEFAULT_AGENT_PREFS, '');
      if (raw.trim().length === 0) {
        this.cachedHostDefaultAgentPrefsMap = {};
        return this.cachedHostDefaultAgentPrefsMap;
      }
      const parsed = JSON.parse(raw) as Record<string, OrbitHostDefaultAgentPrefs>;
      this.cachedHostDefaultAgentPrefsMap = parsed !== null && typeof parsed === 'object' ? parsed : {};
      return this.cachedHostDefaultAgentPrefsMap;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read host default agent prefs map', err as Object);
      return {};
    }
  }

  public getHostDefaultAgentPrefs(hostId: string): OrbitHostDefaultAgentPrefs | null {
    const scopeKey = hostId.trim().length > 0 ? hostId.trim() : '__default__';
    const map = this.getHostDefaultAgentPrefsMap();
    const entry = map[scopeKey];
    if (entry === undefined || entry === null) {
      return null;
    }
    return {
      provider: typeof entry.provider === 'string' ? entry.provider.trim() : '',
      model: typeof entry.model === 'string' ? entry.model.trim() : '',
      effort: typeof entry.effort === 'string' ? entry.effort.trim() : ''
    };
  }

  public saveHostDefaultAgentPrefs(hostId: string, next: OrbitHostDefaultAgentPrefs): void {
    const scopeKey = hostId.trim().length > 0 ? hostId.trim() : '__default__';
    if (!this.hasStorage()) {
      return;
    }
    try {
      const map = this.getHostDefaultAgentPrefsMap();
      map[scopeKey] = {
        provider: next.provider.trim(),
        model: next.model.trim(),
        effort: next.effort.trim()
      };
      this.cachedHostDefaultAgentPrefsMap = map;
      this.writeStringSync(KEY_HOST_DEFAULT_AGENT_PREFS, JSON.stringify(map), 'host default agent prefs');
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to save host default agent prefs', err as Object);
    }
  }

  public getSidePanelStateJson(): string {
    if (this.prefs === null) {
      return '';
    }
    try {
      const stored = this.prefs.getSync(ORBIT_SIDE_PANEL_STORAGE_KEY, '');
      return typeof stored === 'string' ? stored : '';
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read sidePanel state', err as Object);
      return '';
    }
  }

  public setSidePanelStateJson(payloadJson: string, onAsyncFailure?: () => void): boolean {
    if (this.prefs === null) {
      return false;
    }
    try {
      const existing = this.prefs.getSync(ORBIT_SIDE_PANEL_STORAGE_KEY, UNSET_STRING_SENTINEL);
      if (typeof existing === 'string' && existing === payloadJson && !this.hasUnflushedWrite) {
        return true;
      }
      if (typeof existing !== 'string' || existing !== payloadJson) {
        this.prefs.putSync(ORBIT_SIDE_PANEL_STORAGE_KEY, payloadJson);
        this.hasUnflushedWrite = true;
      }
      this.schedulePrefsFlush('sidePanel state', onAsyncFailure);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to save sidePanel state', err as Object);
      return false;
    }
  }

  public getSidebarWidthVp(): number {
    if (this.prefs === null) {
      return 0;
    }
    try {
      const stored = this.prefs.getSync(KEY_SIDEBAR_WIDTH_VP, 0);
      return typeof stored === 'number' && Number.isFinite(stored) ? stored : 0;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read sidebar width', err as Object);
      return 0;
    }
  }

  public setSidebarWidthVp(widthVp: number): void {
    if (this.prefs === null || !Number.isFinite(widthVp) || widthVp <= 0) {
      return;
    }
    this.writePrefsOnlyPositiveNumberSync(KEY_SIDEBAR_WIDTH_VP, Math.round(widthVp), 'sidebar width');
  }

  public getSidePanelWidthVp(): number {
    if (this.prefs === null) {
      return 0;
    }
    try {
      const stored = this.prefs.getSync(KEY_SIDE_PANEL_WIDTH_VP, 0);
      return typeof stored === 'number' && Number.isFinite(stored) ? stored : 0;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to read side panel width', err as Object);
      return 0;
    }
  }

  public setSidePanelWidthVp(widthVp: number): void {
    if (this.prefs === null || !Number.isFinite(widthVp) || widthVp <= 0) {
      return;
    }
    this.writePrefsOnlyPositiveNumberSync(KEY_SIDE_PANEL_WIDTH_VP, Math.round(widthVp), 'side panel width');
  }

  private parseStringArray(json: string): string[] {
    try {
      const parsed = JSON.parse(json) as Object;
      if (!Array.isArray(parsed)) {
        return [];
      }
      const out: string[] = [];
      for (let i = 0; i < parsed.length; i++) {
        const item = parsed[i] as Object;
        if (typeof item === 'string' && item.length > 0) {
          out.push(item);
        }
      }
      return out;
    } catch (err) {
      orbitLogWarn('OrbitPrefs', 'Failed to parse string array JSON', err as Object);
      return [];
    }
  }

  private parseDraftPrefsText(raw: string): OrbitDraftPrefs | null {
    const out: OrbitDraftPrefs = {
      provider: '',
      model: '',
      effort: '',
      permissionMode: '',
      sidebarProjectSort: '',
      sidebarThreadFilter: ''
    };
    let hasAny = false;
    const lines = raw.split('\n');
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      const eq = line.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const key = line.substring(0, eq).trim();
      const val = line.substring(eq + 1).trim();
      if (key === 'provider') {
        out.provider = val;
        hasAny = true;
      } else if (key === 'model') {
        out.model = val;
        hasAny = true;
      } else if (key === 'effort') {
        out.effort = val;
        hasAny = true;
      } else if (key === 'permissionMode') {
        out.permissionMode = val;
        hasAny = true;
      } else if (key === 'sidebarProjectSort') {
        out.sidebarProjectSort = val;
        hasAny = true;
      } else if (key === 'sidebarThreadFilter') {
        out.sidebarThreadFilter = val;
        hasAny = true;
      }
    }
    return hasAny ? out : null;
  }
}
