/**
 * Scoped RPC adapter for PR-6 Settings & Tier-2 Extensions.
 *
 * Strictly returns `OrbitScopedActionOutcome<T>` with zero global toast or `lastError` side effects,
 * keeping Settings subpages isolated across multi-host switches.
 */

import { OrbitCoreBridge } from '../OrbitCoreBridge';
import {
  CliHarnessStatusDto,
  CliHarnessUpdateReportDto,
  ExternalMcpServerRecordDto,
  InstalledPluginDto,
  ManagedSkillRecordDto,
  OrbitScopedActionOutcome,
  ProjectMemoryItemDto,
  SandboxPolicyDto,
  UsageInsightsSnapshotDto
} from '../OrbitTypes';

function failOutcome<T>(err: Object | null, fallback: string): OrbitScopedActionOutcome<T> {
  const msg = err !== null ? ((err as Error).message ?? '') : '';
  return {
    ok: false,
    data: null,
    errorDetail: msg.length > 0 ? msg : fallback
  };
}

function okOutcome<T>(data: T): OrbitScopedActionOutcome<T> {
  return {
    ok: true,
    data: data,
    errorDetail: ''
  };
}

function normalizeOptionalExactCwd(cwd?: string | null): string | null {
  return cwd !== undefined && cwd !== null && cwd.trim().length > 0 ? cwd : null;
}

export interface OrbitSettingsExtensionsHost {
  getBridge(): OrbitCoreBridge | null;
  reloadFleetAfterMutation(): void;
  reloadHostAfterMutationAsync(hostId: string): Promise<void>;
}

export class OrbitSettingsExtensionsService {
  private readonly host: OrbitSettingsExtensionsHost;

  constructor(host: OrbitSettingsExtensionsHost) {
    this.host = host;
  }

  public exportHostPairingUriScoped(hostId: string): OrbitScopedActionOutcome<string> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return failOutcome<string>(null, 'Host unavailable');
    }
    try {
      const uri = bridge.exportHostPairingUri(cleanHost).trim();
      if (uri.length === 0) {
        return failOutcome<string>(null, 'Pairing URI is empty');
      }
      return okOutcome<string>(uri);
    } catch (err) {
      return failOutcome<string>(err as Object, 'Failed to export pairing URI');
    }
  }

  public applyRelayToFleetScoped(rawRelayUrl: string): OrbitScopedActionOutcome<number> {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return failOutcome<number>(null, 'Native core unavailable');
    }
    try {
      const count = bridge.applyRelayToFleet(rawRelayUrl.trim());
      this.host.reloadFleetAfterMutation();
      return okOutcome<number>(count);
    } catch (err) {
      return failOutcome<number>(err as Object, 'Failed to apply relay across fleet');
    }
  }

  public async getUsageInsightsScoped(
    hostId: string,
    days: number
  ): Promise<OrbitScopedActionOutcome<UsageInsightsSnapshotDto>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return failOutcome<UsageInsightsSnapshotDto>(null, 'Host unavailable');
    }
    try {
      const raw = await bridge.getUsageInsightsJson(cleanHost, days);
      const parsed = JSON.parse(raw) as UsageInsightsSnapshotDto;
      return okOutcome<UsageInsightsSnapshotDto>(parsed);
    } catch (err) {
      return failOutcome<UsageInsightsSnapshotDto>(err as Object, 'Failed to load usage insights');
    }
  }

  public async listExternalMcpServersScoped(
    hostId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<ExternalMcpServerRecordDto[]>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return failOutcome<ExternalMcpServerRecordDto[]>(null, 'Host unavailable');
    }
    try {
      const raw = await bridge.listExternalMcpServersJson(cleanHost, normalizeOptionalExactCwd(cwd));
      const parsed = JSON.parse(raw) as ExternalMcpServerRecordDto[];
      return okOutcome<ExternalMcpServerRecordDto[]>(Array.isArray(parsed) ? parsed : []);
    } catch (err) {
      return failOutcome<ExternalMcpServerRecordDto[]>(err as Object, 'Failed to load MCP servers');
    }
  }

  public async toggleExternalMcpServerScoped(
    hostId: string,
    serverId: string,
    enabled: boolean,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanServer = serverId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanServer.length === 0) {
      return failOutcome<boolean>(null, 'Invalid MCP server parameters');
    }
    try {
      await bridge.toggleExternalMcpServerJson(
        cleanHost,
        cleanServer,
        enabled,
        normalizeOptionalExactCwd(cwd)
      );
      return okOutcome<boolean>(enabled);
    } catch (err) {
      return failOutcome<boolean>(err as Object, 'Failed to toggle MCP server');
    }
  }

  public async listManagedSkillsScoped(
    hostId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<ManagedSkillRecordDto[]>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return failOutcome<ManagedSkillRecordDto[]>(null, 'Host unavailable');
    }
    try {
      const raw = await bridge.listManagedSkillsJson(cleanHost, normalizeOptionalExactCwd(cwd));
      const parsed = JSON.parse(raw) as ManagedSkillRecordDto[];
      return okOutcome<ManagedSkillRecordDto[]>(Array.isArray(parsed) ? parsed : []);
    } catch (err) {
      return failOutcome<ManagedSkillRecordDto[]>(err as Object, 'Failed to load skills');
    }
  }

  public async listProjectMemoriesScoped(
    hostId: string,
    cwd: string,
    limit: number = 100
  ): Promise<OrbitScopedActionOutcome<ProjectMemoryItemDto[]>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || cwd.trim().length === 0) {
      return failOutcome<ProjectMemoryItemDto[]>(null, 'Host or project directory unavailable');
    }
    try {
      const raw = await bridge.listProjectMemoriesJson(cleanHost, cwd, limit);
      const parsed = JSON.parse(raw) as ProjectMemoryItemDto[];
      return okOutcome<ProjectMemoryItemDto[]>(Array.isArray(parsed) ? parsed : []);
    } catch (err) {
      return failOutcome<ProjectMemoryItemDto[]>(err as Object, 'Failed to load project memories');
    }
  }

  public async confirmProjectMemoryScoped(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanId = memoryId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanId.length === 0) {
      return failOutcome<boolean>(null, 'Invalid memory parameters');
    }
    try {
      await bridge.confirmProjectMemoryJson(cleanHost, cleanId, normalizeOptionalExactCwd(cwd));
      return okOutcome<boolean>(true);
    } catch (err) {
      return failOutcome<boolean>(err as Object, 'Failed to confirm project memory');
    }
  }

  public async deleteProjectMemoryScoped(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanId = memoryId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanId.length === 0) {
      return failOutcome<boolean>(null, 'Invalid memory parameters');
    }
    try {
      await bridge.deleteProjectMemoryJson(cleanHost, cleanId, normalizeOptionalExactCwd(cwd));
      return okOutcome<boolean>(true);
    } catch (err) {
      return failOutcome<boolean>(err as Object, 'Failed to delete project memory');
    }
  }

  public async listPluginsScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<InstalledPluginDto[]>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return failOutcome<InstalledPluginDto[]>(null, 'Host unavailable');
    }
    try {
      const raw = await bridge.listPluginsJson(cleanHost);
      const parsed = JSON.parse(raw) as InstalledPluginDto[];
      return okOutcome<InstalledPluginDto[]>(Array.isArray(parsed) ? parsed : []);
    } catch (err) {
      return failOutcome<InstalledPluginDto[]>(err as Object, 'Failed to load plugins');
    }
  }

  public async setPluginEnabledScoped(
    hostId: string,
    pluginId: string,
    enabled: boolean
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanPlugin = pluginId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanPlugin.length === 0) {
      return failOutcome<boolean>(null, 'Invalid plugin parameters');
    }
    try {
      await bridge.setPluginEnabledJson(cleanHost, cleanPlugin, enabled);
      return okOutcome<boolean>(enabled);
    } catch (err) {
      return failOutcome<boolean>(err as Object, 'Failed to update plugin state');
    }
  }

  public async getSandboxConfigScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<SandboxPolicyDto | null>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return failOutcome<SandboxPolicyDto | null>(null, 'Host unavailable');
    }
    try {
      const raw = await bridge.getSandboxConfigJson(cleanHost);
      const parsed = raw.trim() === 'null' ? null : (JSON.parse(raw) as SandboxPolicyDto | null);
      return okOutcome<SandboxPolicyDto | null>(parsed);
    } catch (err) {
      return failOutcome<SandboxPolicyDto | null>(err as Object, 'Failed to load sandbox config');
    }
  }

  public async listCliHarnessesScoped(
    hostId: string,
    includeAcp: boolean = true
  ): Promise<OrbitScopedActionOutcome<CliHarnessStatusDto[]>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return failOutcome<CliHarnessStatusDto[]>(null, 'Host unavailable');
    }
    try {
      const raw = await bridge.listCliHarnessesJson(cleanHost, includeAcp);
      const parsed = JSON.parse(raw) as CliHarnessStatusDto[];
      return okOutcome<CliHarnessStatusDto[]>(Array.isArray(parsed) ? parsed : []);
    } catch (err) {
      return failOutcome<CliHarnessStatusDto[]>(err as Object, 'Failed to inspect CLI harnesses');
    }
  }

  public async updateCliHarnessesScoped(
    hostId: string,
    harnessIds: string[],
    includeAcp: boolean,
    refreshModels: boolean
  ): Promise<OrbitScopedActionOutcome<CliHarnessUpdateReportDto>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return failOutcome<CliHarnessUpdateReportDto>(null, 'Host unavailable');
    }
    try {
      const raw = await bridge.updateCliHarnessesJson(
        cleanHost,
        JSON.stringify(harnessIds),
        includeAcp,
        refreshModels
      );
      const parsed = JSON.parse(raw) as CliHarnessUpdateReportDto;
      await this.host.reloadHostAfterMutationAsync(cleanHost).catch((_e: Object): void => {});
      return okOutcome<CliHarnessUpdateReportDto>(parsed);
    } catch (err) {
      return failOutcome<CliHarnessUpdateReportDto>(err as Object, 'Failed to update CLI harnesses');
    }
  }
}
