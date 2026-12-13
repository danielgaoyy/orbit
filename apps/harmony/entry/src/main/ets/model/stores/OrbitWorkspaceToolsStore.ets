/**
 * Scoped Workspace Files, PTY Terminals, Mission Board (CAS), Worktree Handoff,
 * Workspace v2 CRUD, Dev Scripts, and Workspace Peers Store.
 *
 * Extracted from `OrbitHarmonyStore.ets` with:
 * - Zero-allocation UTF-8 encoding in `sendScopedTerminalUtf8` via `utf8BytesOf`.
 * - Bounded `scopedTerminalGridByKey` cache + full host eviction (`evictHost`).
 */

import { OrbitCoreBridge } from '../OrbitCoreBridge';
import { OrbitHapticPreset } from '../OrbitDeviceBridge';
import { utf8BytesOf } from '../helpers/OrbitCryptoFsHelpers';
import { orbitLogWarn } from '../OrbitLogger';
import {
  AgentCardDto,
  basenameOfPath,
  CreateWorkspaceEntryRequestDto,
  CreateWorkspaceV2RequestDto,
  cwdPathsEquivalent,
  DeleteWorkspaceEntryRequestDto,
  ExecuteWorktreeHandoffRequestDto,
  hasBoardCasConflict,
  HostDetailDto,
  nonBlankPath,
  normalizeWorkspaceRelPath,
  OrbitCrossHostFileTarget,
  OrbitHostRootEntry,
  OrbitProjectDirectoryGroupInput,
  OrbitScopedActionOutcome,
  OrbitWorkspaceBoardDraft,
  PreviewWorktreeHandoffRequestDto,
  QuotedDiffSnippet,
  ReadWorkspaceFileRequestDto,
  RenameWorkspaceEntryRequestDto,
  resolveAuthoritativeProjectWorkspaces,
  resolveUniqueCrossHostFileTarget,
  SpawnWorkspacePeerRequestDto,
  TerminalScreenDeltaDto,
  TerminalScreenDto,
  UpdateWorkspaceBoardCasRequestDto,
  WorkspaceBoardCasResultDto,
  WorkspaceBoardSnapshotDto,
  WorkspaceDto,
  WorkspaceEventRecordDto,
  WorkspaceFileViewDto,
  WorkspaceFileWriteResultDto,
  WorkspaceScriptInfoDto,
  WorktreeHandoffOutcomeDto,
  WorktreeHandoffPreviewDto,
  WriteWorkspaceFileRequestDto
} from '../OrbitTypes';
import { OrbitFleetStore } from './OrbitFleetStore';
import { OrbitShellStore } from './OrbitShellStore';
import { encodeSidePanelKeyTuple } from './OrbitSidePanelStore';
import { isScopeKeyForHost } from './OrbitStoreCacheEviction';
import {
  OrbitScopedBoardData,
  OrbitScopedBoardSaveOutcome,
  OrbitWorkspaceFileWriteOutcome,
  OrbitWorktreeHandoffContext
} from './OrbitStoreContracts';

export interface OrbitWorkspaceToolsHost {
  getBridge(): OrbitCoreBridge | null;
  getFleetStore(): OrbitFleetStore;
  getShellStore(): OrbitShellStore;
  getSelectedHostId(): string;
  getActiveCwd(): string;
  getCurrentAgent(): AgentCardDto | null;
  getComposerProvider(): string;
  getScopedHostDetail(hostId: string): HostDetailDto | null;
  ensureScopedHostDetailAsync(hostId: string): void;
  reloadHostAsync(hostId: string): void;
  resolveInheritedNonPlanMode(): string;
  bumpGitPanelRevision(): void;
  bumpTerminalPanelRevision(): void;
  bumpPanelDataRevision(): void;
  attachFileBadge(relPath: string): void;
  appendQuotedSnippet(snippet: QuotedDiffSnippet): void;
  showToast(message: string, isError: boolean): void;
  showToastResource(res: Resource, isError: boolean, detail?: string): void;
  triggerHapticPreset(preset: OrbitHapticPreset): void;
}

const MAX_SCOPED_TERMINAL_GRID_ENTRIES: number = 32;

@ObservedV2
export class OrbitWorkspaceToolsStore {
  @Trace public terminalPanelRevision: number = 0;

  public terminalCols: number = 72;
  public terminalGridRows: number = 22;

  private readonly workspaceBoardDrafts: Map<string, OrbitWorkspaceBoardDraft> =
    new Map<string, OrbitWorkspaceBoardDraft>();
  private readonly scopedTerminalGridByKey: Map<string, string> = new Map<string, string>();
  private readonly host: OrbitWorkspaceToolsHost;

  constructor(host: OrbitWorkspaceToolsHost) {
    this.host = host;
  }

  public evictHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    this.clearScopedTerminalGridCache(cleanHost);
    const toDelete: string[] = [];
    this.workspaceBoardDrafts.forEach((_v: OrbitWorkspaceBoardDraft, k: string): void => {
      if (isScopeKeyForHost(k, cleanHost)) {
        toDelete.push(k);
      }
    });
    for (let i = 0; i < toDelete.length; i += 1) {
      this.workspaceBoardDrafts.delete(toDelete[i]);
    }
  }

  public clearScopedTerminalGridCache(hostId: string, slot?: number): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    if (slot !== undefined) {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      this.scopedTerminalGridByKey.delete(
        encodeSidePanelKeyTuple(['pty_grid', cleanHost, `${normalizedSlot}`])
      );
      return;
    }
    const prefix = encodeSidePanelKeyTuple(['pty_grid', cleanHost, '']).slice(0, -3);
    const toDelete: string[] = [];
    this.scopedTerminalGridByKey.forEach((_v: string, k: string): void => {
      if (k.startsWith(prefix)) {
        toDelete.push(k);
      }
    });
    for (let i = 0; i < toDelete.length; i += 1) {
      this.scopedTerminalGridByKey.delete(toDelete[i]);
    }
  }

  // --- Scoped Workspace Files & Protected File Save Helpers ---

  public loadScopedWorkspaceFiles(
    hostId: string,
    cwd: string,
    triggerRemoteFetch: boolean = false
  ): string[] {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return [];
    }
    if (triggerRemoteFetch) {
      try {
        bridge.fetchWorkspaceFiles(cleanHost, cleanCwd);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'fetchScopedWorkspaceFiles failed', err as Object);
      }
    }
    try {
      return JSON.parse(bridge.workspaceFilesJson(cleanHost, cleanCwd)) as string[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedWorkspaceFiles failed', err as Object);
      return [];
    }
  }

  private isNotFoundWorkspaceFileError(err: Object): boolean {
    const msg = ((err as Error).message ?? '').toLowerCase();
    return (
      msg.indexOf('not found') >= 0 ||
      msg.indexOf('no such file') >= 0 ||
      msg.indexOf('enoent') >= 0 ||
      msg.indexOf('does not exist') >= 0 ||
      msg.indexOf('is a directory') >= 0
    );
  }

  public async readScopedWorkspaceFile(
    hostId: string,
    cwd: string,
    path: string,
    rethrowTransient: boolean = false
  ): Promise<WorkspaceFileViewDto | null> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(path);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return null;
    }
    try {
      const json = await bridge.readWorkspaceFileJson(cleanHost, cleanCwd, cleanPath);
      return JSON.parse(json) as WorkspaceFileViewDto;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'readScopedWorkspaceFile failed', err as Object);
      if (rethrowTransient && !this.isNotFoundWorkspaceFileError(err as Object)) {
        throw err as Error;
      }
      return null;
    }
  }

  public async readScopedWorkspaceFileOutcome(
    hostId: string,
    cwd: string,
    path: string
  ): Promise<OrbitScopedActionOutcome<WorkspaceFileViewDto>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const rawCwd = nonBlankPath(cwd);
    const cleanCwd = rawCwd.length > 0 ? rawCwd : '~';
    const cleanPath = nonBlankPath(path);
    if (bridge === null || cleanHost.length === 0 || cleanPath.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const json = await bridge.readWorkspaceFileJson(cleanHost, cleanCwd, cleanPath);
      return {
        ok: true,
        data: JSON.parse(json) as WorkspaceFileViewDto,
        errorDetail: ''
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'readScopedWorkspaceFileOutcome failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public resolveUniqueCrossHostFileTargetForPath(
    rawPath: string,
    excludeHostId?: string
  ): OrbitCrossHostFileTarget | null {
    const fleetStore = this.host.getFleetStore();
    const rootsByHost: Map<string, Set<string>> = new Map<string, Set<string>>();
    const pushRoot = (hid: string | null | undefined, candidate: string | null | undefined): void => {
      if (hid === null || hid === undefined || candidate === null || candidate === undefined) {
        return;
      }
      const h = hid.trim();
      const c = nonBlankPath(candidate);
      if (h.length === 0 || c.length === 0 || c === '~' || c.startsWith('~/')) {
        return;
      }
      let set = rootsByHost.get(h);
      if (set === undefined) {
        set = new Set<string>();
        rootsByHost.set(h, set);
      }
      set.add(c);
    };

    const projects = fleetStore.projects;
    for (let i = 0; i < projects.length; i += 1) {
      const project = projects[i];
      for (let j = 0; j < project.directories.length; j += 1) {
        pushRoot(project.host_id, project.directories[j]);
      }
    }

    const hosts = fleetStore.hosts;
    for (let i = 0; i < hosts.length; i += 1) {
      const hid = hosts[i].host_id;
      const detail = fleetStore.getCachedHostDetail(hid);
      if (detail === null) {
        continue;
      }
      for (let j = 0; j < detail.discovered_projects.length; j += 1) {
        pushRoot(hid, detail.discovered_projects[j].path);
      }
      for (let j = 0; j < detail.workspaces.length; j += 1) {
        const ws = detail.workspaces[j];
        pushRoot(hid, ws.cwd);
        pushRoot(hid, ws.source_cwd);
        pushRoot(hid, ws.project_root);
      }
      for (let j = 0; j < detail.agents.length; j += 1) {
        pushRoot(hid, detail.agents[j].cwd);
      }
    }

    const entries: OrbitHostRootEntry[] = [];
    rootsByHost.forEach((set: Set<string>, hid: string): void => {
      const roots: string[] = [];
      set.forEach((r: string): void => {
        roots.push(r);
      });
      entries.push({ hostId: hid, roots: roots });
    });
    return resolveUniqueCrossHostFileTarget(rawPath, entries, excludeHostId);
  }

  public async readScopedWorkspaceFileChunk(
    req: ReadWorkspaceFileRequestDto
  ): Promise<OrbitScopedActionOutcome<WorkspaceFileViewDto>> {
    const bridge = this.host.getBridge();
    const cleanHost = req.host_id.trim();
    const cleanCwd = nonBlankPath(req.cwd);
    const cleanPath = nonBlankPath(req.path);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const payload: ReadWorkspaceFileRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        path: cleanPath,
        offset_bytes: req.offset_bytes !== undefined && req.offset_bytes !== null && req.offset_bytes >= 0
          ? Math.floor(req.offset_bytes)
          : null,
        max_bytes: req.max_bytes !== undefined && req.max_bytes !== null && req.max_bytes > 0
          ? Math.floor(req.max_bytes)
          : null,
        expected_etag: req.expected_etag !== undefined && req.expected_etag !== null && req.expected_etag.trim().length > 0
          ? req.expected_etag.trim()
          : null
      };
      const json = await bridge.readWorkspaceFileRequestJson(JSON.stringify(payload));
      const view = JSON.parse(json) as WorkspaceFileViewDto;
      return { ok: true, data: view, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'readScopedWorkspaceFileChunk failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async saveScopedWorkspaceFile(
    hostId: string,
    cwd: string,
    path: string,
    content: string,
    expectedEtag: string | null = null,
    force: boolean = false
  ): Promise<OrbitWorkspaceFileWriteOutcome> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(path);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return {
        ok: false,
        conflict: false,
        etag: '',
        currentContent: null,
        errorMessage: 'Target file is unavailable'
      };
    }
    try {
      const req: WriteWorkspaceFileRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        path: cleanPath,
        content: content,
        expected_etag: expectedEtag,
        force: force
      };
      const rawResult = await bridge.writeWorkspaceFileJson(JSON.stringify(req));
      if (rawResult === undefined || rawResult === null || rawResult.trim().length === 0) {
        this.host.showToast('Save failed: empty write receipt from host', true);
        return {
          ok: false,
          conflict: false,
          etag: '',
          currentContent: null,
          errorMessage: 'Empty write receipt from host.'
        };
      }
      let parsed: WorkspaceFileWriteResultDto | null = null;
      try {
        const candidate: Object | null = JSON.parse(rawResult) as Object | null;
        if (candidate !== null && typeof candidate === 'object' && !Array.isArray(candidate)) {
          parsed = candidate as WorkspaceFileWriteResultDto;
        }
      } catch (_parseErr) {
        parsed = null;
      }
      if (parsed === null) {
        this.host.showToast('Save failed: invalid write receipt from host', true);
        return {
          ok: false,
          conflict: false,
          etag: '',
          currentContent: null,
          errorMessage: 'Invalid write receipt from host.'
        };
      }
      const receiptHost = typeof parsed.host_id === 'string' ? parsed.host_id.trim() : '';
      const receiptCwd = typeof parsed.cwd === 'string' ? nonBlankPath(parsed.cwd) : '';
      const receiptPath = typeof parsed.path === 'string' ? nonBlankPath(parsed.path) : '';
      const receiptSizeValid = typeof parsed.size_bytes === 'number' &&
        Number.isSafeInteger(parsed.size_bytes) &&
        parsed.size_bytes >= 0;
      const targetMatches =
        receiptHost.length > 0 &&
        receiptCwd.length > 0 &&
        receiptPath.length > 0 &&
        receiptHost === cleanHost &&
        cwdPathsEquivalent(receiptCwd, cleanCwd) &&
        normalizeWorkspaceRelPath(receiptPath, cleanCwd) === normalizeWorkspaceRelPath(cleanPath, cleanCwd);
      if (!targetMatches || !receiptSizeValid) {
        const reason = !targetMatches && receiptHost.length > 0
          ? 'Write receipt target mismatch.'
          : 'Invalid write receipt from host.';
        this.host.showToast(`Save failed: ${reason}`, true);
        return {
          ok: false,
          conflict: false,
          etag: '',
          currentContent: null,
          errorMessage: reason
        };
      }
      if (parsed.conflict !== undefined && parsed.conflict !== null) {
        const conflictObj: Object = parsed.conflict as Object;
        const conflictIsObj = typeof conflictObj === 'object' && !Array.isArray(conflictObj);
        const conflictEtag = conflictIsObj && typeof parsed.conflict.current_etag === 'string'
          ? parsed.conflict.current_etag.trim()
          : '';
        const conflictSizeValid = conflictIsObj &&
          typeof parsed.conflict.current_size_bytes === 'number' &&
          Number.isSafeInteger(parsed.conflict.current_size_bytes) &&
          parsed.conflict.current_size_bytes >= 0;
        if (!conflictIsObj || conflictEtag.length === 0 || !conflictSizeValid) {
          this.host.showToast('Save failed: malformed conflict receipt from host', true);
          return {
            ok: false,
            conflict: false,
            etag: '',
            currentContent: null,
            errorMessage: 'Malformed conflict receipt from host.'
          };
        }
        this.host.showToast('Save conflict: file modified on host', true);
        return {
          ok: false,
          conflict: true,
          etag: conflictEtag,
          currentContent: parsed.conflict.current_content ?? null,
          errorMessage: 'File changed on host since it was opened.'
        };
      }
      const receiptEtag = typeof parsed.etag === 'string' ? parsed.etag.trim() : '';
      if (receiptEtag.length === 0) {
        const reason = 'Incomplete write receipt from host.';
        this.host.showToast(`Save failed: ${reason}`, true);
        return {
          ok: false,
          conflict: false,
          etag: '',
          currentContent: null,
          errorMessage: reason
        };
      }
      this.host.showToast(`Saved ${basenameOfPath(cleanPath)}`, false);
      this.host.triggerHapticPreset('success');
      return {
        ok: true,
        conflict: false,
        etag: receiptEtag,
        currentContent: null,
        errorMessage: ''
      };
    } catch (err) {
      const msg = (err as Error).message || 'Save failed';
      orbitLogWarn('OrbitStore', 'saveScopedWorkspaceFile failed', err as Object);
      this.host.showToast(msg, true);
      return {
        ok: false,
        conflict: false,
        etag: '',
        currentContent: null,
        errorMessage: msg
      };
    }
  }

  public async createScopedWorkspaceEntry(
    hostId: string,
    cwd: string,
    path: string,
    isDir: boolean,
    initialContent: string | null
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(path);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return false;
    }
    try {
      const req: CreateWorkspaceEntryRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        path: cleanPath,
        is_dir: isDir,
        initial_content: initialContent
      };
      await bridge.createWorkspaceEntryJson(JSON.stringify(req));
      bridge.fetchWorkspaceFiles(cleanHost, cleanCwd);
      this.host.bumpGitPanelRevision();
      this.host.showToast(`Created ${basenameOfPath(cleanPath)}`, false);
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createScopedWorkspaceEntry failed', err as Object);
      this.host.showToast((err as Error).message || 'Create failed', true);
      return false;
    }
  }

  public async renameScopedWorkspaceEntry(
    hostId: string,
    cwd: string,
    oldPath: string,
    newPath: string
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanOld = nonBlankPath(oldPath);
    const cleanNew = nonBlankPath(newPath);
    if (
      bridge === null ||
      cleanHost.length === 0 ||
      cleanCwd.length === 0 ||
      cleanOld.length === 0 ||
      cleanNew.length === 0
    ) {
      return false;
    }
    try {
      const req: RenameWorkspaceEntryRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        old_path: cleanOld,
        new_path: cleanNew
      };
      await bridge.renameWorkspaceEntryJson(JSON.stringify(req));
      bridge.fetchWorkspaceFiles(cleanHost, cleanCwd);
      this.host.bumpGitPanelRevision();
      this.host.showToast(`Renamed to ${basenameOfPath(cleanNew)}`, false);
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'renameScopedWorkspaceEntry failed', err as Object);
      this.host.showToast((err as Error).message || 'Rename failed', true);
      return false;
    }
  }

  public async deleteScopedWorkspaceEntry(
    hostId: string,
    cwd: string,
    path: string
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(path);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return false;
    }
    try {
      const req: DeleteWorkspaceEntryRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        path: cleanPath
      };
      await bridge.deleteWorkspaceEntryJson(JSON.stringify(req));
      bridge.fetchWorkspaceFiles(cleanHost, cleanCwd);
      this.host.bumpGitPanelRevision();
      this.host.showToast(`Deleted ${basenameOfPath(cleanPath)}`, false);
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'deleteScopedWorkspaceEntry failed', err as Object);
      this.host.showToast((err as Error).message || 'Delete failed', true);
      return false;
    }
  }

  public quoteScopedFileIntoComposer(
    hostId: string,
    cwd: string,
    filePath: string,
    loadedContent: string
  ): void {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(filePath);
    if (cleanHost.length === 0 || cleanPath.length === 0) {
      return;
    }
    const relPath = cleanCwd.length > 0 && cleanPath.startsWith(`${cleanCwd}/`)
      ? cleanPath.slice(cleanCwd.length + 1)
      : cleanPath;
    const activeCwd = this.host.getActiveCwd();
    if (
      cleanHost === this.host.getSelectedHostId() &&
      cleanCwd.length > 0 &&
      activeCwd.trim().length > 0 &&
      cwdPathsEquivalent(cleanCwd, activeCwd)
    ) {
      this.host.attachFileBadge(relPath);
      return;
    }
    const originPath = cleanCwd.length > 0
      ? `${cleanHost}:${cleanCwd.replace(/\/+$/, '')}/${relPath.replace(/^\/+/, '')}`
      : `${cleanHost}:${relPath}`;
    const trimmedContent = loadedContent.length > 6000
      ? `${loadedContent.slice(0, 6000)}\n/* … truncated … */`
      : loadedContent;
    const next: QuotedDiffSnippet = {
      id: `file_quote_${Date.now()}_${Math.floor(Math.random() * 1000)}`,
      path: originPath,
      lineLabel: basenameOfPath(relPath),
      content: trimmedContent.length > 0 ? trimmedContent : `(empty file: ${originPath})`,
      kind: 'file_quote'
    };
    this.host.appendQuotedSnippet(next);
    this.host.showToast(`Quoted ${basenameOfPath(relPath)} into composer`, false);
    this.host.triggerHapticPreset('selection');
  }

  // --- Scoped PTY Terminal Helpers ---

  public loadScopedTerminalScreen(hostId: string, slot: number): TerminalScreenDto | null {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return null;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      const raw = bridge.terminalScreenSlotJson(cleanHost, normalizedSlot);
      return JSON.parse(raw) as TerminalScreenDto | null;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedTerminalScreen failed', err as Object);
      return null;
    }
  }

  public loadScopedTerminalDelta(
    hostId: string,
    slot: number,
    sinceRevision: number
  ): TerminalScreenDeltaDto | null {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return null;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      const safeSince = sinceRevision > 0 ? Math.floor(sinceRevision) : 0;
      const raw = bridge.terminalScreenDeltaSlotJson(cleanHost, normalizedSlot, safeSince);
      return JSON.parse(raw) as TerminalScreenDeltaDto | null;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedTerminalDelta failed', err as Object);
      return null;
    }
  }

  public sendScopedTerminalBytes(hostId: string, slot: number, bytes: Uint8Array): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || bytes.length === 0) {
      return;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      bridge.sendTerminalBytes(cleanHost, normalizedSlot, bytes);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'sendScopedTerminalBytes failed', err as Object);
    }
  }

  public sendScopedTerminalUtf8(hostId: string, slot: number, raw: string): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || raw.length === 0) {
      return;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      bridge.sendTerminalBytes(cleanHost, normalizedSlot, utf8BytesOf(raw));
    } catch (err) {
      orbitLogWarn('OrbitStore', 'sendScopedTerminalUtf8 failed', err as Object);
    }
  }

  public resizeScopedTerminalIfChanged(
    hostId: string,
    slot: number,
    cols: number,
    rows: number
  ): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0) {
      return;
    }
    const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
    const clampedCols = Math.max(24, Math.min(240, Math.floor(cols)));
    const clampedRows = Math.max(8, Math.min(120, Math.floor(rows)));
    const key = encodeSidePanelKeyTuple(['pty_grid', cleanHost, `${normalizedSlot}`]);
    const sig = `${clampedCols}x${clampedRows}`;
    if (this.scopedTerminalGridByKey.get(key) === sig) {
      return;
    }
    try {
      bridge.resizeTerminalSlot(cleanHost, normalizedSlot, clampedCols, clampedRows);
      if (this.scopedTerminalGridByKey.size >= MAX_SCOPED_TERMINAL_GRID_ENTRIES) {
        this.scopedTerminalGridByKey.clear();
      }
      this.scopedTerminalGridByKey.set(key, sig);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resizeScopedTerminalIfChanged failed', err as Object);
    }
  }

  public startScopedTerminal(
    hostId: string,
    cwd: string,
    cols?: number,
    rows?: number,
    slot: number = 1
  ): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0) {
      return;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      bridge.startTerminalSlot(
        cleanHost,
        cleanCwd.length > 0 ? cleanCwd : '~',
        cols !== undefined && cols >= 24 ? Math.floor(cols) : this.terminalCols,
        rows !== undefined && rows >= 8 ? Math.floor(rows) : this.terminalGridRows,
        normalizedSlot
      );
      this.clearScopedTerminalGridCache(cleanHost, normalizedSlot);
      this.host.triggerHapticPreset('action');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startScopedTerminal failed', err as Object);
      this.host.showToastResource($r('app.string.terminal_start_failed'), true);
    }
  }

  public attachScopedTerminal(hostId: string, terminalId: string, slot: number): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || terminalId.trim().length === 0) {
      return;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      bridge.attachTerminal(cleanHost, terminalId, normalizedSlot);
      this.clearScopedTerminalGridCache(cleanHost, normalizedSlot);
      this.terminalPanelRevision += 1;
      this.host.bumpTerminalPanelRevision();
      this.host.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'attachScopedTerminal failed', err as Object);
    }
  }

  public killScopedTerminal(hostId: string, terminalId: string): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanTermId = terminalId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanTermId.length === 0) {
      return;
    }
    try {
      bridge.killTerminal(cleanHost, cleanTermId);
      this.clearScopedTerminalGridCache(cleanHost);
      this.host.reloadHostAsync(cleanHost);
      this.terminalPanelRevision += 1;
      this.host.bumpTerminalPanelRevision();
      this.host.showToastResource($r('app.string.terminal_closed_toast'), false);
      this.host.triggerHapticPreset('action');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'killScopedTerminal failed', err as Object);
      this.host.showToastResource($r('app.string.terminal_close_failed'), true);
    }
  }

  public extractTerminalScreenPlainText(screen: TerminalScreenDto | null): string {
    if (screen === null || screen.rows_data.length === 0) {
      return '';
    }
    const lines: string[] = [];
    for (let i = 0; i < screen.rows_data.length; i += 1) {
      let line = '';
      const spans = screen.rows_data[i].spans;
      for (let j = 0; j < spans.length; j += 1) {
        line += spans[j].text;
      }
      lines.push(line.replace(/\s+$/, ''));
    }
    while (lines.length > 0 && lines[lines.length - 1].length === 0) {
      lines.pop();
    }
    return lines.join('\n');
  }

  public quoteScopedTerminalIntoComposer(screen: TerminalScreenDto | null, cwd: string): void {
    const snapshot = this.extractTerminalScreenPlainText(screen);
    if (snapshot.length === 0) {
      this.host.showToast('Terminal buffer is empty', true);
      return;
    }
    const cleanCwd = nonBlankPath(cwd);
    const label = cleanCwd.length > 0 ? `terminal:${basenameOfPath(cleanCwd)}` : 'terminal';
    const next: QuotedDiffSnippet = {
      id: `term_${Date.now()}`,
      path: label,
      lineLabel: label,
      content: snapshot,
      kind: 'terminal'
    };
    this.host.appendQuotedSnippet(next);
    this.host.showToast('Quoted terminal output into composer', false);
    this.host.triggerHapticPreset('selection');
  }

  // --- Scoped Mission Workspace Board & Peers Helpers ---

  public verifyScopedWorkspace(
    detail: HostDetailDto,
    cwd: string,
    explicitWorkspaceId: string,
    agentId: string | null
  ): WorkspaceDto | null {
    const cleanCwd = nonBlankPath(cwd);
    const cleanAgent = agentId !== null ? agentId.trim() : '';
    const explicitWs = explicitWorkspaceId.trim();

    let agentFound = false;
    let agentWorkspaceId = '';
    let agentWorkspace: WorkspaceDto | null = null;
    if (cleanAgent.length > 0) {
      for (let i = 0; i < detail.agents.length; i += 1) {
        const ag = detail.agents[i];
        if (ag.agent_id === cleanAgent) {
          agentFound = true;
          if (ag.workspace_id !== null && ag.workspace_id.trim().length > 0) {
            agentWorkspaceId = ag.workspace_id.trim();
          }
          break;
        }
      }
      if (!agentFound) {
        return null;
      }
      if (agentWorkspaceId.length > 0) {
        for (let i = 0; i < detail.workspaces.length; i += 1) {
          if (detail.workspaces[i].workspace_id === agentWorkspaceId) {
            agentWorkspace = detail.workspaces[i];
            break;
          }
        }
        if (agentWorkspace === null) {
          return null;
        }
      }
    }

    const cwdMatches: WorkspaceDto[] = [];
    if (cleanCwd.length > 0) {
      for (let i = 0; i < detail.workspaces.length; i += 1) {
        if (cwdPathsEquivalent(detail.workspaces[i].cwd, cleanCwd, null)) {
          cwdMatches.push(detail.workspaces[i]);
        }
      }
    }

    if (agentWorkspace !== null) {
      if (explicitWs.length > 0 && explicitWs !== agentWorkspace.workspace_id) {
        return null;
      }
      if (cleanCwd.length > 0 && !cwdPathsEquivalent(agentWorkspace.cwd, cleanCwd, null)) {
        return null;
      }
      return agentWorkspace;
    }

    if (cleanCwd.length > 0) {
      if (cwdMatches.length !== 1) {
        return null;
      }
      const uniqueMatch = cwdMatches[0];
      if (explicitWs.length > 0 && uniqueMatch.workspace_id !== explicitWs) {
        return null;
      }
      return uniqueMatch;
    }

    if (explicitWs.length > 0) {
      let explicitMatch: WorkspaceDto | null = null;
      for (let i = 0; i < detail.workspaces.length; i += 1) {
        if (detail.workspaces[i].workspace_id === explicitWs) {
          explicitMatch = detail.workspaces[i];
          break;
        }
      }
      if (explicitMatch === null) {
        return null;
      }
      let sameCwdCount = 0;
      for (let i = 0; i < detail.workspaces.length; i += 1) {
        if (cwdPathsEquivalent(detail.workspaces[i].cwd, explicitMatch.cwd, null)) {
          sameCwdCount += 1;
        }
      }
      return sameCwdCount === 1 ? explicitMatch : null;
    }

    return null;
  }

  public loadScopedWorkspaceBoard(
    hostId: string,
    cwd: string,
    workspaceId: string,
    agentId: string | null,
    triggerRemoteFetch: boolean = false
  ): OrbitScopedBoardData {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const detail = this.host.getScopedHostDetail(cleanHost);

    if (detail === null) {
      if (triggerRemoteFetch && cleanHost.length > 0) {
        this.host.ensureScopedHostDetailAsync(cleanHost);
      }
      return {
        workspace: null,
        workspaceId: '',
        workspaceVerified: false,
        snapshotLoaded: false,
        content: '',
        revision: 0,
        updatedBy: '',
        boardPath: '',
        peers: [],
        events: []
      };
    }

    const workspace = this.verifyScopedWorkspace(detail, cleanCwd, workspaceId, agentId);
    const resolvedWsId = workspace !== null ? workspace.workspace_id : '';
    const workspaceVerified = workspace !== null && resolvedWsId.length > 0;

    const peers: AgentCardDto[] = [];
    if (workspaceVerified) {
      for (let i = 0; i < detail.agents.length; i += 1) {
        const ag = detail.agents[i];
        const archived = ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.length > 0;
        if (ag.workspace_id === resolvedWsId && !archived && ag.status.state !== 'closed') {
          peers.push(ag);
        }
      }
    }

    let snapshotLoaded = false;
    let content = '';
    let revision = 0;
    let updatedBy = '';
    let boardPath = '';
    let events: WorkspaceEventRecordDto[] = [];

    if (bridge !== null && cleanHost.length > 0 && workspaceVerified) {
      if (triggerRemoteFetch) {
        try {
          bridge.fetchWorkspaceBoard(cleanHost, resolvedWsId);
          bridge.fetchWorkspaceEvents(cleanHost, resolvedWsId, 30);
        } catch (err) {
          orbitLogWarn('OrbitStore', 'fetchScopedWorkspaceBoard failed', err as Object);
        }
      }
      try {
        const snapJson = bridge.workspaceBoardJson(cleanHost, resolvedWsId);
        if (snapJson !== undefined && snapJson !== null && snapJson.trim().length > 0) {
          const parsedSnap: Object | null = JSON.parse(snapJson) as Object | null;
          if (parsedSnap !== null && typeof parsedSnap === 'object') {
            const snap = parsedSnap as WorkspaceBoardSnapshotDto;
            if (typeof snap.content === 'string') {
              snapshotLoaded = true;
              content = snap.content;
              revision = typeof snap.revision === 'number' ? snap.revision : 0;
              updatedBy = snap.updated_by ?? '';
              boardPath = snap.board_path ?? '';
            }
          }
        }
      } catch (err) {
        snapshotLoaded = false;
        orbitLogWarn('OrbitStore', 'loadScopedWorkspaceBoard snapshot failed', err as Object);
      }
      try {
        const eventsJson = bridge.workspaceEventsJson(cleanHost, resolvedWsId);
        if (eventsJson !== undefined && eventsJson !== null && eventsJson.trim().length > 0) {
          const parsedEvents: Object | null = JSON.parse(eventsJson) as Object | null;
          if (Array.isArray(parsedEvents)) {
            events = parsedEvents as WorkspaceEventRecordDto[];
          }
        }
      } catch (err) {
        orbitLogWarn('OrbitStore', 'loadScopedWorkspaceBoard events failed', err as Object);
      }
    }

    return {
      workspace: workspace,
      workspaceId: resolvedWsId,
      workspaceVerified: workspaceVerified,
      snapshotLoaded: snapshotLoaded,
      content: content,
      revision: revision,
      updatedBy: updatedBy,
      boardPath: boardPath,
      peers: peers,
      events: events
    };
  }

  public getWorkspaceBoardDraft(targetKey: string): OrbitWorkspaceBoardDraft | null {
    const clean = targetKey.trim();
    if (clean.length === 0) {
      return null;
    }
    const found = this.workspaceBoardDrafts.get(clean);
    if (found === undefined) {
      return null;
    }
    return {
      content: found.content,
      baseRevision: found.baseRevision
    };
  }

  public setWorkspaceBoardDraft(targetKey: string, content: string, baseRevision: number): void {
    const clean = targetKey.trim();
    if (clean.length === 0) {
      return;
    }
    this.workspaceBoardDrafts.set(clean, {
      content: content,
      baseRevision: Math.max(0, Math.floor(baseRevision))
    });
  }

  public clearWorkspaceBoardDraft(targetKey: string): void {
    const clean = targetKey.trim();
    if (clean.length === 0) {
      return;
    }
    this.workspaceBoardDrafts.delete(clean);
  }

  public isHostBoardCasSupported(hostId: string): boolean {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return false;
    }
    const detail = this.host.getScopedHostDetail(cleanHost);
    if (detail !== null && detail.host !== undefined && detail.host !== null) {
      return detail.host.board_cas_supported === true;
    }
    const hosts = this.host.getFleetStore().hosts;
    for (let i = 0; i < hosts.length; i += 1) {
      if (hosts[i].host_id === cleanHost) {
        return hosts[i].board_cas_supported === true;
      }
    }
    return false;
  }

  public async saveScopedWorkspaceBoardWithCas(
    hostId: string,
    workspaceId: string,
    content: string,
    expectedRevision: number,
    force: boolean = false,
    expectedCwd: string = '',
    expectedAgentId: string | null = null
  ): Promise<OrbitScopedBoardSaveOutcome> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return {
        ok: false,
        conflict: false,
        currentRevision: 0,
        currentContent: '',
        errorMessage: '',
        errorCode: 'unbound'
      };
    }
    const detail = this.host.getScopedHostDetail(cleanHost);
    if (detail === null) {
      return {
        ok: false,
        conflict: false,
        currentRevision: 0,
        currentContent: '',
        errorMessage: '',
        errorCode: 'loading'
      };
    }
    const verified = this.verifyScopedWorkspace(detail, expectedCwd, cleanWs, expectedAgentId);
    if (verified === null || verified.workspace_id !== cleanWs) {
      return {
        ok: false,
        conflict: false,
        currentRevision: 0,
        currentContent: '',
        errorMessage: '',
        errorCode: 'changed'
      };
    }
    let hasLoadedSnapshot = false;
    let liveRevision = 0;
    let liveContent = '';
    try {
      const snapJson = bridge.workspaceBoardJson(cleanHost, cleanWs);
      if (snapJson !== undefined && snapJson !== null && snapJson.trim().length > 0) {
        const parsedSnap: Object | null = JSON.parse(snapJson) as Object | null;
        if (parsedSnap !== null && typeof parsedSnap === 'object') {
          const snap = parsedSnap as WorkspaceBoardSnapshotDto;
          if (typeof snap.content === 'string') {
            hasLoadedSnapshot = true;
            liveContent = snap.content;
            liveRevision = typeof snap.revision === 'number' ? snap.revision : 0;
          }
        }
      }
    } catch (_err) {
      hasLoadedSnapshot = false;
    }
    if (!hasLoadedSnapshot) {
      return {
        ok: false,
        conflict: false,
        currentRevision: 0,
        currentContent: '',
        errorMessage: '',
        errorCode: 'snapshot_not_loaded'
      };
    }
    const detailBoard = detail.workspace_boards !== undefined && detail.workspace_boards !== null
      ? detail.workspace_boards[cleanWs]
      : undefined;
    if (detailBoard !== undefined && typeof detailBoard.revision === 'number' && detailBoard.revision > liveRevision) {
      liveRevision = detailBoard.revision;
      if (typeof detailBoard.content === 'string') {
        liveContent = detailBoard.content;
      }
    }
    if (!force && detail.host.board_cas_supported !== true) {
      return {
        ok: false,
        conflict: false,
        currentRevision: liveRevision,
        currentContent: liveContent,
        errorMessage: '',
        errorCode: 'cas_unsupported'
      };
    }
    if (!force && hasBoardCasConflict(expectedRevision, liveRevision)) {
      return {
        ok: false,
        conflict: true,
        currentRevision: liveRevision,
        currentContent: liveContent,
        errorMessage: '',
        errorCode: 'cas_conflict'
      };
    }
    try {
      const req: UpdateWorkspaceBoardCasRequestDto = {
        host_id: cleanHost,
        workspace_id: cleanWs,
        content: content,
        section: null,
        updated_by: 'harmony-user',
        expected_revision: force ? null : Math.max(0, Math.floor(expectedRevision))
      };
      const raw = await bridge.updateWorkspaceBoardCasJson(JSON.stringify(req));
      const parsed = JSON.parse(raw) as WorkspaceBoardCasResultDto;
      const returnedBoard = parsed.board;
      const returnedRev = returnedBoard !== undefined && returnedBoard !== null && typeof returnedBoard.revision === 'number'
        ? returnedBoard.revision
        : liveRevision;
      const returnedContent = returnedBoard !== undefined && returnedBoard !== null && typeof returnedBoard.content === 'string'
        ? returnedBoard.content
        : liveContent;
      this.host.bumpPanelDataRevision();
      if (parsed.conflict) {
        return {
          ok: false,
          conflict: true,
          currentRevision: returnedRev,
          currentContent: returnedContent,
          errorMessage: '',
          errorCode: 'cas_conflict'
        };
      }
      if (parsed.ok) {
        return {
          ok: true,
          conflict: false,
          currentRevision: returnedRev,
          currentContent: returnedContent,
          errorMessage: '',
          errorCode: ''
        };
      }
      return {
        ok: false,
        conflict: false,
        currentRevision: returnedRev,
        currentContent: returnedContent,
        errorMessage: '',
        errorCode: 'rpc_error'
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'saveScopedWorkspaceBoardWithCas failed', err as Object);
      const detailMsg = err instanceof Error ? err.message.trim() : String(err).trim();
      const isCasUnsupported = detailMsg.toLowerCase().indexOf('board_cas_unsupported') >= 0;
      return {
        ok: false,
        conflict: false,
        currentRevision: liveRevision,
        currentContent: liveContent,
        errorMessage: detailMsg,
        errorCode: isCasUnsupported ? 'cas_unsupported' : 'rpc_error'
      };
    }
  }

  public async saveScopedWorkspaceBoard(
    hostId: string,
    workspaceId: string,
    content: string,
    expectedCwd: string = '',
    expectedAgentId: string | null = null
  ): Promise<boolean> {
    const res = await this.saveScopedWorkspaceBoardWithCas(
      hostId,
      workspaceId,
      content,
      0,
      true,
      expectedCwd,
      expectedAgentId
    );
    return res.ok;
  }

  // --- Worktree Handoff, Workspace v2 & Dev Scripts Helpers ---

  public async previewScopedWorktreeHandoff(
    req: PreviewWorktreeHandoffRequestDto
  ): Promise<OrbitScopedActionOutcome<WorktreeHandoffPreviewDto>> {
    const bridge = this.host.getBridge();
    const cleanHost = req.host_id.trim();
    const cleanWs = req.workspace_id.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const payload: PreviewWorktreeHandoffRequestDto = {
        host_id: cleanHost,
        workspace_id: cleanWs,
        source_agent_id: req.source_agent_id !== undefined && req.source_agent_id !== null && req.source_agent_id.trim().length > 0
          ? req.source_agent_id.trim()
          : null,
        direction: req.direction,
        target_workspace_id: req.target_workspace_id !== undefined && req.target_workspace_id !== null && req.target_workspace_id.trim().length > 0
          ? req.target_workspace_id.trim()
          : null,
        include_committed: req.include_committed
      };
      const raw = await bridge.previewWorktreeHandoffJson(JSON.stringify(payload));
      const preview = JSON.parse(raw) as WorktreeHandoffPreviewDto;
      return { ok: true, data: preview, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'previewScopedWorktreeHandoff failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async executeScopedWorktreeHandoff(
    req: ExecuteWorktreeHandoffRequestDto
  ): Promise<OrbitScopedActionOutcome<WorktreeHandoffOutcomeDto>> {
    const bridge = this.host.getBridge();
    const cleanHost = req.host_id.trim();
    const cleanWs = req.workspace_id.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const payload: ExecuteWorktreeHandoffRequestDto = {
        host_id: cleanHost,
        workspace_id: cleanWs,
        source_agent_id: req.source_agent_id !== undefined && req.source_agent_id !== null && req.source_agent_id.trim().length > 0
          ? req.source_agent_id.trim()
          : null,
        direction: req.direction,
        mode: req.mode,
        target_workspace_id: req.target_workspace_id !== undefined && req.target_workspace_id !== null && req.target_workspace_id.trim().length > 0
          ? req.target_workspace_id.trim()
          : null,
        include_committed: req.include_committed,
        branch: req.branch !== undefined && req.branch !== null && req.branch.trim().length > 0
          ? req.branch.trim()
          : null,
        allow_three_way_conflicts: req.allow_three_way_conflicts
      };
      const raw = await bridge.executeWorktreeHandoffJson(JSON.stringify(payload));
      const outcome = JSON.parse(raw) as WorktreeHandoffOutcomeDto;
      this.host.reloadHostAsync(cleanHost);
      this.host.bumpGitPanelRevision();
      this.host.bumpPanelDataRevision();
      return { ok: true, data: outcome, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'executeScopedWorktreeHandoff failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public createWorkspaceV2(req: CreateWorkspaceV2RequestDto): boolean {
    const bridge = this.host.getBridge();
    const cleanHost = req.host_id.trim();
    const cleanCwd = nonBlankPath(req.source_cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      const payload: CreateWorkspaceV2RequestDto = {
        host_id: cleanHost,
        source_cwd: cleanCwd,
        title: req.title !== undefined && req.title !== null && req.title.trim().length > 0 ? req.title.trim() : null,
        isolation: req.isolation ?? 'local',
        worktree_mode: req.worktree_mode ?? 'branch_off',
        worktree_branch: req.worktree_branch !== undefined && req.worktree_branch !== null && req.worktree_branch.trim().length > 0
          ? req.worktree_branch.trim()
          : null,
        base_ref: req.base_ref !== undefined && req.base_ref !== null && req.base_ref.trim().length > 0
          ? req.base_ref.trim()
          : null,
        pr_number: req.pr_number !== undefined && req.pr_number !== null && req.pr_number > 0
          ? Math.floor(req.pr_number)
          : null
      };
      bridge.createWorkspaceV2Json(JSON.stringify(payload));
      this.host.reloadHostAsync(cleanHost);
      this.host.bumpPanelDataRevision();
      this.host.showToastResource($r('app.string.workspace_create_dispatched'), false);
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createWorkspaceV2 failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      this.host.showToastResource(
        detail.length > 0
          ? $r('app.string.workspace_create_failed_detail', detail)
          : $r('app.string.workspace_create_failed'),
        true,
        detail
      );
      return false;
    }
  }

  public async archiveWorkspaceV2(
    hostId: string,
    workspaceId: string,
    keepAgentsUnclassified: boolean
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      await bridge.archiveWorkspaceV2Json(cleanHost, cleanWs, keepAgentsUnclassified);
      this.host.reloadHostAsync(cleanHost);
      this.host.bumpPanelDataRevision();
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'archiveWorkspaceV2 failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async unarchiveWorkspace(
    hostId: string,
    workspaceId: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      await bridge.unarchiveWorkspaceJson(cleanHost, cleanWs);
      this.host.reloadHostAsync(cleanHost);
      this.host.bumpPanelDataRevision();
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'unarchiveWorkspace failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async renameWorkspace(
    hostId: string,
    workspaceId: string,
    title: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    const cleanTitle = title.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0 || cleanTitle.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      await bridge.renameWorkspaceConfirmedJson(cleanHost, cleanWs, cleanTitle);
      this.host.reloadHostAsync(cleanHost);
      this.host.bumpPanelDataRevision();
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'renameWorkspace failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public requestWorkspaceScripts(hostId: string, workspaceId: string): boolean {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return false;
    }
    try {
      bridge.requestWorkspaceScripts(cleanHost, cleanWs);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'requestWorkspaceScripts failed', err as Object);
      return false;
    }
  }

  public getWorkspaceScripts(hostId: string, workspaceId: string): WorkspaceScriptInfoDto[] {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return [];
    }
    const detail = this.host.getScopedHostDetail(cleanHost);
    if (detail === null || detail.workspace_scripts === undefined || detail.workspace_scripts === null) {
      return [];
    }
    const list = detail.workspace_scripts[cleanWs];
    return Array.isArray(list) ? list : [];
  }

  public startWorkspaceScript(hostId: string, workspaceId: string, scriptName: string): boolean {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    const cleanName = scriptName.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0 || cleanName.length === 0) {
      return false;
    }
    try {
      bridge.startWorkspaceScriptJson(cleanHost, cleanWs, cleanName);
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startWorkspaceScript failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      this.host.showToastResource(
        detail.length > 0
          ? $r('app.string.scripts_start_failed_detail', detail)
          : $r('app.string.scripts_start_failed'),
        true,
        detail
      );
      return false;
    }
  }

  public stopWorkspaceScript(hostId: string, workspaceId: string, scriptName: string): boolean {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    const cleanName = scriptName.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0 || cleanName.length === 0) {
      return false;
    }
    try {
      bridge.stopWorkspaceScriptJson(cleanHost, cleanWs, cleanName);
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'stopWorkspaceScript failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      this.host.showToastResource(
        detail.length > 0
          ? $r('app.string.scripts_stop_failed_detail', detail)
          : $r('app.string.scripts_stop_failed'),
        true,
        detail
      );
      return false;
    }
  }

  public resolveProjectWorkspaces(
    hostId: string,
    projectCwd: string,
    projectDirectories?: string[],
    targetGroupId?: string
  ): WorkspaceDto[] {
    const cleanHost = hostId.trim();
    const detail = this.host.getScopedHostDetail(cleanHost);
    if (detail === null) {
      return [];
    }
    const primary = nonBlankPath(projectCwd);
    const fallbackDirs: string[] = [];
    if (primary.length > 0) {
      fallbackDirs.push(primary);
    }
    if (projectDirectories !== undefined && projectDirectories !== null) {
      for (let i = 0; i < projectDirectories.length; i += 1) {
        const d = nonBlankPath(projectDirectories[i]);
        if (d.length > 0 && fallbackDirs.indexOf(d) < 0) {
          fallbackDirs.push(d);
        }
      }
    }
    const hostGroups: OrbitProjectDirectoryGroupInput[] = [];
    let resolvedTargetId = (targetGroupId ?? '').trim();
    const sidebarView = this.host.getFleetStore().sidebarView;
    const groups = sidebarView !== null && Array.isArray(sidebarView.projects)
      ? sidebarView.projects
      : [];
    let matchedSidebarGroupWorkspaceIds: string[] | null = null;
    for (let i = 0; i < groups.length; i += 1) {
      const g = groups[i];
      if (g.host_id !== cleanHost) {
        continue;
      }
      hostGroups.push({
        id: g.id,
        primaryCwd: g.primary_cwd,
        directories: g.directories
      });
      const isTargetMatch = resolvedTargetId.length > 0
        ? g.id === resolvedTargetId
        : (primary.length > 0 && cwdPathsEquivalent(g.primary_cwd, primary, null));
      if (isTargetMatch) {
        if (resolvedTargetId.length === 0) {
          resolvedTargetId = g.id;
        }
        if (Array.isArray(g.workspace_ids)) {
          matchedSidebarGroupWorkspaceIds = g.workspace_ids;
        }
      }
    }
    if (matchedSidebarGroupWorkspaceIds !== null) {
      const idSet = new Set<string>(matchedSidebarGroupWorkspaceIds);
      const projected: WorkspaceDto[] = [];
      for (let i = 0; i < detail.workspaces.length; i += 1) {
        const ws = detail.workspaces[i];
        if (idSet.has(ws.workspace_id)) {
          projected.push(ws);
        }
      }
      return projected;
    }
    if (resolvedTargetId.length === 0) {
      if (fallbackDirs.length === 0) {
        return [];
      }
      resolvedTargetId = `__fallback__::${cleanHost}::${fallbackDirs[0]}`;
      hostGroups.push({
        id: resolvedTargetId,
        primaryCwd: fallbackDirs[0],
        directories: fallbackDirs
      });
    } else {
      let targetExists = false;
      for (let i = 0; i < hostGroups.length; i += 1) {
        if (hostGroups[i].id === resolvedTargetId) {
          targetExists = true;
          break;
        }
      }
      if (!targetExists && fallbackDirs.length > 0) {
        hostGroups.push({
          id: resolvedTargetId,
          primaryCwd: fallbackDirs[0],
          directories: fallbackDirs
        });
      }
    }
    return resolveAuthoritativeProjectWorkspaces(detail.workspaces, hostGroups, resolvedTargetId);
  }

  public resolveActiveWorktreeWorkspace(): OrbitWorktreeHandoffContext | null {
    const hostId = this.host.getSelectedHostId().trim();
    if (hostId.length === 0) {
      return null;
    }
    const detail = this.host.getScopedHostDetail(hostId);
    if (detail === null) {
      return null;
    }
    const agent = this.host.getCurrentAgent();
    const explicitWs = agent !== null && agent.workspace_id !== null ? agent.workspace_id.trim() : '';
    const cwd = agent !== null && nonBlankPath(agent.cwd).length > 0 ? agent.cwd : this.host.getActiveCwd();
    const ws = this.verifyScopedWorkspace(detail, cwd, explicitWs, agent !== null ? agent.agent_id : null);
    if (ws === null) {
      return null;
    }
    return {
      hostId: hostId,
      workspaceId: ws.workspace_id,
      sourceAgentId: agent !== null ? agent.agent_id : null,
      cwd: ws.cwd,
      branch: ws.git_branch ?? '',
      isWorktree: ws.is_worktree,
      title: ws.title
    };
  }

  public openWorktreeHandoffSheet(
    hostId: string,
    workspaceId: string,
    sourceAgentId: string | null,
    cwd: string,
    title: string = ''
  ): void {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return;
    }
    this.host.getShellStore().openModal({
      kind: 'worktree_handoff',
      hostId: cleanHost,
      workspaceId: cleanWs,
      agentId: sourceAgentId !== null ? sourceAgentId : undefined,
      cwd: cwd,
      title: title
    });
  }

  public openWorkspaceScriptsSheet(
    hostId: string,
    workspaceId: string,
    title: string = ''
  ): void {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return;
    }
    this.host.getShellStore().openModal({
      kind: 'workspace_scripts',
      hostId: cleanHost,
      workspaceId: cleanWs,
      title: title
    });
  }

  public openCreateWorkspaceV2Sheet(
    hostId: string,
    sourceCwd: string,
    title: string = ''
  ): void {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(sourceCwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return;
    }
    this.host.getShellStore().openModal({
      kind: 'create_workspace_v2',
      hostId: cleanHost,
      cwd: cleanCwd,
      title: title
    });
  }

  public openRenameWorkspaceSheet(
    hostId: string,
    workspaceId: string,
    currentTitle: string = ''
  ): void {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return;
    }
    this.host.getShellStore().openModal({
      kind: 'rename_workspace',
      hostId: cleanHost,
      workspaceId: cleanWs,
      title: currentTitle
    });
  }

  public spawnScopedWorkspacePeer(
    hostId: string,
    workspaceId: string,
    cwd: string,
    handle: string,
    prompt: string,
    provider: string = ''
  ): boolean {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    const cleanPrompt = prompt.trim();
    if (bridge === null || cleanHost.length === 0 || cleanWs.length === 0 || cleanPrompt.length === 0) {
      this.host.showToast(
        cleanWs.length === 0 ? 'No workspace bound to this tab' : 'Enter instructions for the peer',
        true
      );
      return false;
    }
    const cleanHandle = handle.trim();
    const detail = this.host.getScopedHostDetail(cleanHost);
    let resolvedProvider = provider.trim();
    if (resolvedProvider.length === 0 && detail !== null && detail.host.available_providers.length > 0) {
      resolvedProvider = detail.host.available_providers[0];
    }
    if (resolvedProvider.length === 0) {
      resolvedProvider = this.host.getComposerProvider();
    }
    const req: SpawnWorkspacePeerRequestDto = {
      host_id: cleanHost,
      workspace_id: cleanWs,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      provider: resolvedProvider,
      model: null,
      effort: null,
      mode: this.host.resolveInheritedNonPlanMode(),
      initial_prompt: cleanPrompt,
      handle: cleanHandle.length > 0 ? cleanHandle : null
    };
    try {
      const optId = bridge.spawnWorkspacePeerJson(JSON.stringify(req));
      this.host.reloadHostAsync(cleanHost);
      if (optId.length > 0) {
        this.host.showToast(
          cleanHandle.length > 0 ? `Spawned @${cleanHandle}` : 'Spawned workspace peer',
          false
        );
      }
      this.host.bumpPanelDataRevision();
      this.host.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'spawnScopedWorkspacePeer failed', err as Object);
      this.host.showToast((err as Error).message || 'Failed to spawn peer', true);
      return false;
    }
  }
}
