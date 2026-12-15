/**
 * Scoped Side Question (`/btw`) domain store.
 *
 * Owns per-scope thread state, scoped model/provider/thinking-effort/fast-mode overrides,
 * scoped staged attachments (`+` Photos / Camera / Files / Clipboard Paste), streaming answer &
 * thinking token coalescing (33ms cadence so high-frequency streams never clone entry arrays at
 * 60-150Hz), remote cancellation on supersede/revoke/clear, optimistic scope remapping, and
 * promotion to a standalone session.
 */

import { OrbitCoreBridge } from '../OrbitCoreBridge';
import { orbitLogWarn } from '../OrbitLogger';
import {
  OrbitHapticPreset,
  readAuthorizedClipboardImagePngAsync,
  readUriBytesAsync,
  unlinkTempClipboardPreview
} from '../OrbitDeviceBridge';
import {
  AskSideQuestionRequestDto,
  ComposerAttachmentItem,
  ForkAgentResultDto,
  HostCardDto,
  PromoteSideQuestionRequestDto,
  ResolvedModelSelectionDto,
  SideQuestionAttachmentDto,
  SideQuestionEntryDto,
  SideQuestionStepDto,
  SideQuestionThreadDto,
  StagedAttachmentDto,
  WarmSideSessionRequestDto,
  nonBlankPath
} from '../OrbitTypes';
import {
  OrbitSidePanelStore,
  OrbitSidePanelTab,
  canonicalSideQuestionTabId
} from './OrbitSidePanelStore';
import {
  OrbitScopedSideQuestionState,
  OrbitSideQuestionEntryItem,
  SideQuestionEnvelopeDto
} from './OrbitStoreContracts';
import { evictInactiveSideQuestions } from './OrbitStoreCacheEviction';

const STREAM_DELTA_COALESCE_MS: number = 33;

interface PendingDeltaBuffer {
  scopeKey: string;
  entryId: string;
  text: string;
  thinking: string;
  timerId: number;
}

interface SideQuestionStatePatch {
  scopeKey?: string;
  hostId?: string;
  agentId?: string | null;
  cwd?: string;
  provider?: string;
  model?: string | null;
  effort?: string;
  fastMode?: boolean;
  hasModelOverride?: boolean;
  draft?: string;
  stagedAttachments?: ComposerAttachmentItem[];
  isStagingAttachment?: boolean;
  attachmentGeneration?: number;
  prompt?: string;
  answer?: string;
  error?: string;
  streaming?: boolean;
  cancelled?: boolean;
  strategy?: string;
  entries?: OrbitSideQuestionEntryItem[];
  requestId?: string;
  requestToken?: number;
  generation?: number;
}

function patchSideQuestionState(
  base: OrbitScopedSideQuestionState,
  patch: SideQuestionStatePatch
): OrbitScopedSideQuestionState {
  return {
    scopeKey: patch.scopeKey !== undefined ? patch.scopeKey : base.scopeKey,
    hostId: patch.hostId !== undefined ? patch.hostId : base.hostId,
    agentId: patch.agentId !== undefined ? patch.agentId : base.agentId,
    cwd: patch.cwd !== undefined ? patch.cwd : base.cwd,
    provider: patch.provider !== undefined ? patch.provider : base.provider,
    model: patch.model !== undefined ? patch.model : base.model,
    effort: patch.effort !== undefined ? patch.effort : base.effort,
    fastMode: patch.fastMode !== undefined ? patch.fastMode : base.fastMode,
    hasModelOverride:
      patch.hasModelOverride !== undefined ? patch.hasModelOverride : base.hasModelOverride,
    draft: patch.draft !== undefined ? patch.draft : base.draft,
    stagedAttachments:
      patch.stagedAttachments !== undefined ? patch.stagedAttachments : base.stagedAttachments,
    isStagingAttachment:
      patch.isStagingAttachment !== undefined
        ? patch.isStagingAttachment
        : base.isStagingAttachment,
    attachmentGeneration:
      patch.attachmentGeneration !== undefined
        ? patch.attachmentGeneration
        : base.attachmentGeneration,
    prompt: patch.prompt !== undefined ? patch.prompt : base.prompt,
    answer: patch.answer !== undefined ? patch.answer : base.answer,
    error: patch.error !== undefined ? patch.error : base.error,
    streaming: patch.streaming !== undefined ? patch.streaming : base.streaming,
    cancelled: patch.cancelled !== undefined ? patch.cancelled : base.cancelled,
    strategy: patch.strategy !== undefined ? patch.strategy : base.strategy,
    entries: patch.entries !== undefined ? patch.entries : base.entries,
    requestId: patch.requestId !== undefined ? patch.requestId : base.requestId,
    requestToken: patch.requestToken !== undefined ? patch.requestToken : base.requestToken,
    generation: patch.generation !== undefined ? patch.generation : base.generation
  };
}

function isLikelyImageAttachment(path: string, mimeType: string | null | undefined): boolean {
  if (mimeType !== undefined && mimeType !== null && mimeType.trim().toLowerCase().startsWith('image/')) {
    return true;
  }
  const lower = path.trim().toLowerCase();
  return (
    lower.endsWith('.png') ||
    lower.endsWith('.jpg') ||
    lower.endsWith('.jpeg') ||
    lower.endsWith('.webp') ||
    lower.endsWith('.gif') ||
    lower.endsWith('.bmp') ||
    lower.endsWith('.heic') ||
    lower.endsWith('.heif')
  );
}

function basenameOfAttachmentPath(path: string): string {
  const clean = path.trim();
  const slashIdx = Math.max(clean.lastIndexOf('/'), clean.lastIndexOf('\\'));
  if (slashIdx >= 0 && slashIdx + 1 < clean.length) {
    return clean.substring(slashIdx + 1);
  }
  return clean;
}

function toWireSideAttachments(items: ComposerAttachmentItem[]): SideQuestionAttachmentDto[] {
  const out: SideQuestionAttachmentDto[] = [];
  for (let i = 0; i < items.length; i++) {
    const att = items[i];
    out.push({
      path: att.path,
      display_name: att.filename.length > 0 ? att.filename : null,
      mime_type: att.isImage ? 'image/png' : null
    });
  }
  return out;
}

function fromDtoSideAttachments(
  entryId: string,
  dtos: SideQuestionAttachmentDto[] | undefined
): ComposerAttachmentItem[] {
  if (dtos === undefined || dtos.length === 0) {
    return [];
  }
  const out: ComposerAttachmentItem[] = [];
  for (let i = 0; i < dtos.length; i++) {
    const dto = dtos[i];
    const displayName =
      dto.display_name !== undefined && dto.display_name !== null && dto.display_name.trim().length > 0
        ? dto.display_name.trim()
        : basenameOfAttachmentPath(dto.path);
    out.push({
      id: `${entryId}_att_${i}`,
      path: dto.path,
      filename: displayName,
      sizeBytes: 0,
      isImage: isLikelyImageAttachment(dto.path, dto.mime_type),
      localUri: ''
    });
  }
  return out;
}

export interface OrbitSideQuestionHost {
  getBridge(): OrbitCoreBridge | null;
  getSidePanelStore(): OrbitSidePanelStore;
  getAppCacheDir(): string;
  getSelectedHostId(): string;
  getSelectedAgentId(): string;
  isNewSessionDraft(): boolean;
  getActiveCwd(): string;
  getComposerProvider(): string;
  getComposerModel(): string;
  getComposerEffort(): string;
  getComposerFastMode(): boolean;
  getHosts(): HostCardDto[];
  getHostRemovalEpoch(hostId: string): number;
  resolveCurrentScopeTuple(): [string, string | null, string];
  resolveModelSnapshotForScope(hostId: string, agentId: string | null): [string, string | null];
  resolveExecutionDefaultsForScope(
    hostId: string,
    agentId: string | null
  ): [string, string | null, string, boolean];
  resolveModelSelectionForHost(
    hostId: string,
    provider: string,
    desiredModel: string,
    desiredEffort: string,
    agentId?: string | null
  ): ResolvedModelSelectionDto | null;
  providerModelSupportsFastModeForHost(
    hostId: string,
    provider: string,
    modelId: string
  ): boolean;
  reloadHostAfterPromote(hostId: string): void;
  selectAgentAfterPromote(agentId: string): void;
  showToast(message: string, isError: boolean): void;
  triggerHapticPreset(preset: OrbitHapticPreset): void;
}

@ObservedV2
export class OrbitSideQuestionStore {
  @Trace public revision: number = 0;

  private readonly host: OrbitSideQuestionHost;
  private readonly stateByScope: Map<string, OrbitScopedSideQuestionState> =
    new Map<string, OrbitScopedSideQuestionState>();
  private readonly activeScopeByToken: Map<number, string> = new Map<number, string>();
  private readonly pendingDeltaByToken: Map<number, PendingDeltaBuffer> =
    new Map<number, PendingDeltaBuffer>();
  private readonly stagingCountByScope: Map<string, number> = new Map<string, number>();
  private tokenSeq: number = 0;
  private promoting: boolean = false;

  constructor(host: OrbitSideQuestionHost) {
    this.host = host;
  }

  private allocateToken(): number {
    this.tokenSeq += 1;
    return this.tokenSeq;
  }

  private cleanupTempPreviews(items: ComposerAttachmentItem[]): void {
    const cacheDir = this.host.getAppCacheDir();
    if (cacheDir.length === 0 || items.length === 0) {
      return;
    }
    for (let i = 0; i < items.length; i++) {
      const localUri = items[i].localUri;
      if (localUri.length === 0) {
        continue;
      }
      if (!this.isLocalUriReferenced(localUri)) {
        unlinkTempClipboardPreview(localUri, cacheDir);
      }
    }
  }

  private isLocalUriReferenced(localUri: string): boolean {
    let found = false;
    this.stateByScope.forEach((st: OrbitScopedSideQuestionState): void => {
      if (found) {
        return;
      }
      for (let i = 0; i < st.stagedAttachments.length; i++) {
        if (st.stagedAttachments[i].localUri === localUri) {
          found = true;
          return;
        }
      }
      for (let i = 0; i < st.entries.length; i++) {
        const entryAtts = st.entries[i].attachments;
        for (let j = 0; j < entryAtts.length; j++) {
          if (entryAtts[j].localUri === localUri) {
            found = true;
            return;
          }
        }
      }
    });
    return found;
  }

  private clearPendingDeltaForToken(token: number): void {
    const pending = this.pendingDeltaByToken.get(token);
    if (pending === undefined) {
      return;
    }
    if (pending.timerId !== -1) {
      clearTimeout(pending.timerId);
    }
    this.pendingDeltaByToken.delete(token);
  }

  private flushPendingDeltaForToken(token: number): void {
    const pending = this.pendingDeltaByToken.get(token);
    if (pending === undefined) {
      return;
    }
    if (pending.timerId !== -1) {
      clearTimeout(pending.timerId);
    }
    this.pendingDeltaByToken.delete(token);
    if (pending.text.length === 0 && pending.thinking.length === 0) {
      return;
    }
    const ownerScopeKey = this.activeScopeByToken.get(token);
    if (ownerScopeKey === undefined) {
      return;
    }
    const current = this.stateByScope.get(ownerScopeKey);
    if (current === undefined || current.requestToken !== token) {
      return;
    }
    const deltaText = pending.text;
    const deltaThinking = pending.thinking;
    const entryId = pending.entryId;
    const nextEntries: OrbitSideQuestionEntryItem[] = [];
    let latestAnswer = current.answer;
    for (let i = 0; i < current.entries.length; i++) {
      const item = current.entries[i];
      if (item.id === entryId) {
        const nextAnswer = deltaText.length > 0 ? `${item.answer}${deltaText}` : item.answer;
        const nextThinking =
          deltaThinking.length > 0 ? `${item.thinking}${deltaThinking}` : item.thinking;
        latestAnswer = nextAnswer;
        nextEntries.push({
          id: item.id,
          question: item.question,
          answer: nextAnswer,
          thinking: nextThinking,
          error: item.error,
          streaming: item.streaming,
          cancelled: item.cancelled,
          strategy: item.strategy,
          provider: item.provider,
          model: item.model,
          steps: item.steps,
          writeBlocks: item.writeBlocks,
          attachments: item.attachments
        });
      } else {
        nextEntries.push(item);
      }
    }
    this.stateByScope.set(
      ownerScopeKey,
      patchSideQuestionState(current, {
        answer: latestAnswer,
        entries: nextEntries
      })
    );
    this.revision += 1;
  }

  private enqueueDeltaForToken(
    token: number,
    entryId: string,
    deltaText: string,
    deltaThinking: string = ''
  ): void {
    if (deltaText.length === 0 && deltaThinking.length === 0) {
      return;
    }
    const existing = this.pendingDeltaByToken.get(token);
    if (existing !== undefined) {
      existing.text += deltaText;
      existing.thinking += deltaThinking;
      return;
    }
    const ownerScopeKey = this.activeScopeByToken.get(token) ?? '';
    const buf: PendingDeltaBuffer = {
      scopeKey: ownerScopeKey,
      entryId: entryId,
      text: deltaText,
      thinking: deltaThinking,
      timerId: -1
    };
    buf.timerId = setTimeout((): void => {
      buf.timerId = -1;
      this.flushPendingDeltaForToken(token);
    }, STREAM_DELTA_COALESCE_MS);
    this.pendingDeltaByToken.set(token, buf);
  }

  private cancelRemoteIfStreaming(state: OrbitScopedSideQuestionState | undefined): void {
    const bridge = this.host.getBridge();
    if (
      bridge !== null &&
      state !== undefined &&
      state.streaming &&
      state.requestId.length > 0 &&
      state.hostId.length > 0
    ) {
      bridge.cancelSideQuestion(state.hostId, state.requestId).catch((_err: Object): void => {});
    }
  }

  private warmSideSessionBestEffort(state: OrbitScopedSideQuestionState): void {
    const bridge = this.host.getBridge();
    if (bridge === null || state.hostId.trim().length === 0) {
      return;
    }
    const effectiveCwd = nonBlankPath(state.cwd).length > 0 ? nonBlankPath(state.cwd) : '~';
    const warmReq: WarmSideSessionRequestDto = {
      host_id: state.hostId.trim(),
      agent_id: state.agentId,
      cwd: effectiveCwd,
      provider: state.provider,
      model: state.model,
      effort: state.effort.trim().length > 0 ? state.effort.trim() : null,
      fast_mode: state.hasModelOverride ? state.fastMode : (state.fastMode ? true : null)
    };
    bridge.warmSideSessionJson(JSON.stringify(warmReq)).catch((_err: Object): void => {
      // Best-effort 0-token pre-warm
    });
  }

  private buildSideQuestionTab(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): OrbitSidePanelTab {
    return {
      tabId: canonicalSideQuestionTabId(scopeKey),
      kind: 'side_question',
      hostId: hostId,
      agentId: agentId,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : null,
      path: null,
      parentHostId: hostId,
      title: 'Side Q&A',
      closable: true,
      parentAgentId: agentId
    };
  }

  public getState(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): OrbitScopedSideQuestionState {
    const _rev = this.revision;
    if (_rev < 0) {
      // Keep ArkUI V2 reactive subscription on `revision`.
    }
    const existing = this.stateByScope.get(scopeKey);
    if (existing !== undefined) {
      return existing;
    }
    const defaults = this.host.resolveExecutionDefaultsForScope(hostId, agentId);
    return {
      scopeKey: scopeKey,
      hostId: hostId,
      agentId: agentId,
      cwd: cwd,
      provider: defaults[0],
      model: defaults[1],
      effort: defaults[2],
      fastMode: defaults[3],
      hasModelOverride: false,
      draft: '',
      stagedAttachments: [],
      isStagingAttachment: false,
      attachmentGeneration: 0,
      prompt: '',
      answer: '',
      error: '',
      streaming: false,
      cancelled: false,
      strategy: '',
      entries: [],
      requestId: '',
      requestToken: 0,
      generation: 0
    };
  }

  public selectProvider(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    provider: string
  ): void {
    const cleanProvider = provider.trim();
    if (cleanProvider.length === 0) {
      return;
    }
    const cur = this.getState(scopeKey, hostId, agentId, cwd);
    const resolved = this.host.resolveModelSelectionForHost(hostId, cleanProvider, '', '', agentId);
    const nextModel: string | null =
      resolved !== null && resolved.selected_model_id !== null && resolved.selected_model_id.trim().length > 0
        ? resolved.selected_model_id.trim()
        : null;
    const nextEffort: string =
      resolved !== null && resolved.selected_effort !== null
        ? resolved.selected_effort.trim()
        : '';
    const nextFastMode =
      cur.fastMode &&
      this.host.providerModelSupportsFastModeForHost(hostId, cleanProvider, nextModel ?? '');
    const nextState = patchSideQuestionState(cur, {
      provider: cleanProvider,
      model: nextModel,
      effort: nextEffort,
      fastMode: nextFastMode,
      hasModelOverride: true
    });
    this.stateByScope.set(scopeKey, nextState);
    this.revision += 1;
    this.host.triggerHapticPreset('selection');
    this.warmSideSessionBestEffort(nextState);
  }

  public selectModelAndEffort(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    provider: string,
    model: string,
    effort: string
  ): void {
    const cur = this.getState(scopeKey, hostId, agentId, cwd);
    const cleanProvider = provider.trim().length > 0 ? provider.trim() : cur.provider;
    const cleanModel = model.trim();
    const cleanEffort = effort.trim();
    const resolved = this.host.resolveModelSelectionForHost(
      hostId,
      cleanProvider,
      cleanModel,
      cleanEffort,
      agentId
    );
    const finalModel: string | null =
      resolved !== null && resolved.selected_model_id !== null && resolved.selected_model_id.trim().length > 0
        ? resolved.selected_model_id.trim()
        : (cleanModel.length > 0 ? cleanModel : null);
    const finalEffort: string =
      resolved !== null && resolved.selected_effort !== null
        ? resolved.selected_effort.trim()
        : cleanEffort;
    const nextFastMode =
      cur.fastMode &&
      this.host.providerModelSupportsFastModeForHost(hostId, cleanProvider, finalModel ?? '');
    const nextState = patchSideQuestionState(cur, {
      provider: cleanProvider,
      model: finalModel,
      effort: finalEffort,
      fastMode: nextFastMode,
      hasModelOverride: true
    });
    this.stateByScope.set(scopeKey, nextState);
    this.revision += 1;
    this.host.triggerHapticPreset('selection');
    this.warmSideSessionBestEffort(nextState);
  }

  public selectEffort(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    effort: string
  ): void {
    const cur = this.getState(scopeKey, hostId, agentId, cwd);
    const cleanEffort = effort.trim();
    const resolved = this.host.resolveModelSelectionForHost(
      hostId,
      cur.provider,
      cur.model ?? '',
      cleanEffort,
      agentId
    );
    const finalEffort =
      resolved !== null && resolved.selected_effort !== null
        ? resolved.selected_effort.trim()
        : cleanEffort;
    const nextState = patchSideQuestionState(cur, {
      effort: finalEffort,
      hasModelOverride: true
    });
    this.stateByScope.set(scopeKey, nextState);
    this.revision += 1;
  }

  public toggleFastMode(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): void {
    const cur = this.getState(scopeKey, hostId, agentId, cwd);
    const nextFastMode = !cur.fastMode;
    this.stateByScope.set(
      scopeKey,
      patchSideQuestionState(cur, {
        fastMode: nextFastMode,
        hasModelOverride: true
      })
    );
    this.revision += 1;
    this.host.triggerHapticPreset('selection');
  }

  private bumpStagingCount(scopeKey: string, delta: number, expectedGen: number): void {
    const prevCount = this.stagingCountByScope.get(scopeKey) ?? 0;
    const nextCount = Math.max(0, prevCount + delta);
    if (nextCount === 0) {
      this.stagingCountByScope.delete(scopeKey);
    } else {
      this.stagingCountByScope.set(scopeKey, nextCount);
    }
    const cur = this.stateByScope.get(scopeKey);
    if (cur !== undefined && cur.attachmentGeneration === expectedGen) {
      const nextFlag = nextCount > 0;
      if (cur.isStagingAttachment !== nextFlag) {
        this.stateByScope.set(scopeKey, patchSideQuestionState(cur, { isStagingAttachment: nextFlag }));
        this.revision += 1;
      }
    }
  }

  public async attachUri(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    uri: string,
    fallbackName: string,
    fallbackMime: string,
    forceImage: boolean
  ): Promise<boolean> {
    const cleanUri = uri.trim();
    const cleanHost = hostId.trim();
    const bridge = this.host.getBridge();
    if (cleanUri.length === 0 || cleanHost.length === 0 || bridge === null) {
      if (cleanHost.length === 0) {
        this.host.showToast('Select a host first to attach files', true);
      }
      return false;
    }
    const initial = this.getState(scopeKey, cleanHost, agentId, cwd);
    const expectedGen = initial.attachmentGeneration;
    const removalEpoch = this.host.getHostRemovalEpoch(cleanHost);
    if (!this.stateByScope.has(scopeKey)) {
      this.stateByScope.set(scopeKey, initial);
    }
    this.bumpStagingCount(scopeKey, 1, expectedGen);
    try {
      const loaded = await readUriBytesAsync(cleanUri, fallbackName, fallbackMime);
      const mid = this.stateByScope.get(scopeKey);
      if (
        mid === undefined ||
        mid.attachmentGeneration !== expectedGen ||
        this.host.getBridge() !== bridge ||
        this.host.getHostRemovalEpoch(cleanHost) !== removalEpoch
      ) {
        return false;
      }
      const isImage = forceImage || loaded.mimeType.startsWith('image/');
      const rawJson = await bridge.stageAttachmentJson(
        cleanHost,
        loaded.filename,
        loaded.mimeType,
        loaded.bytes
      );
      const latest = this.stateByScope.get(scopeKey);
      if (
        latest === undefined ||
        latest.attachmentGeneration !== expectedGen ||
        this.host.getBridge() !== bridge ||
        this.host.getHostRemovalEpoch(cleanHost) !== removalEpoch
      ) {
        return false;
      }
      const staged = JSON.parse(rawJson) as StagedAttachmentDto;
      const item: ComposerAttachmentItem = {
        id: `sq_att_${Date.now()}_${latest.stagedAttachments.length}`,
        path: staged.path,
        filename: staged.filename.length > 0 ? staged.filename : loaded.filename,
        sizeBytes: staged.size_bytes,
        isImage: isImage,
        localUri: isImage ? cleanUri : ''
      };
      this.stateByScope.set(
        scopeKey,
        patchSideQuestionState(latest, {
          stagedAttachments: latest.stagedAttachments.concat([item])
        })
      );
      this.revision += 1;
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitSideQuestion', 'attachUri failed', err as Object);
      const latest = this.stateByScope.get(scopeKey);
      if (latest !== undefined && latest.attachmentGeneration === expectedGen) {
        this.host.showToast((err as Error).message || 'Failed to attach file', true);
      }
      return false;
    } finally {
      this.bumpStagingCount(scopeKey, -1, expectedGen);
    }
  }

  public async pasteClipboardImage(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const bridge = this.host.getBridge();
    if (cleanHost.length === 0 || bridge === null) {
      this.host.showToast('Select a host first to attach images', true);
      return false;
    }
    const initial = this.getState(scopeKey, cleanHost, agentId, cwd);
    const expectedGen = initial.attachmentGeneration;
    const removalEpoch = this.host.getHostRemovalEpoch(cleanHost);
    if (!this.stateByScope.has(scopeKey)) {
      this.stateByScope.set(scopeKey, initial);
    }
    this.bumpStagingCount(scopeKey, 1, expectedGen);
    let previewPathToClean = '';
    const cacheDir = this.host.getAppCacheDir();
    try {
      const encoded = await readAuthorizedClipboardImagePngAsync(cacheDir);
      if (encoded === null || encoded.bytes.length === 0) {
        const mid = this.stateByScope.get(scopeKey);
        if (mid !== undefined && mid.attachmentGeneration === expectedGen) {
          this.host.showToast('No image in clipboard', false);
        }
        return false;
      }
      previewPathToClean = encoded.previewPath;
      const mid = this.stateByScope.get(scopeKey);
      if (
        mid === undefined ||
        mid.attachmentGeneration !== expectedGen ||
        this.host.getBridge() !== bridge ||
        this.host.getHostRemovalEpoch(cleanHost) !== removalEpoch
      ) {
        unlinkTempClipboardPreview(previewPathToClean, cacheDir);
        return false;
      }
      const rawJson = await bridge.stageAttachmentJson(
        cleanHost,
        encoded.filename,
        'image/png',
        encoded.bytes
      );
      const latest = this.stateByScope.get(scopeKey);
      if (
        latest === undefined ||
        latest.attachmentGeneration !== expectedGen ||
        this.host.getBridge() !== bridge ||
        this.host.getHostRemovalEpoch(cleanHost) !== removalEpoch
      ) {
        unlinkTempClipboardPreview(previewPathToClean, cacheDir);
        return false;
      }
      const staged = JSON.parse(rawJson) as StagedAttachmentDto;
      const item: ComposerAttachmentItem = {
        id: `sq_clip_${Date.now()}_${latest.stagedAttachments.length}`,
        path: staged.path,
        filename: staged.filename.length > 0 ? staged.filename : encoded.filename,
        sizeBytes: staged.size_bytes,
        isImage: true,
        localUri: encoded.localUri
      };
      this.stateByScope.set(
        scopeKey,
        patchSideQuestionState(latest, {
          stagedAttachments: latest.stagedAttachments.concat([item])
        })
      );
      previewPathToClean = '';
      this.revision += 1;
      this.host.showToast('Pasted image from clipboard', false);
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      if (previewPathToClean.length > 0) {
        unlinkTempClipboardPreview(previewPathToClean, cacheDir);
      }
      orbitLogWarn('OrbitSideQuestion', 'pasteClipboardImage failed', err as Object);
      const latest = this.stateByScope.get(scopeKey);
      if (latest !== undefined && latest.attachmentGeneration === expectedGen) {
        this.host.showToast((err as Error).message || 'Failed to paste image', true);
      }
      return false;
    } finally {
      this.bumpStagingCount(scopeKey, -1, expectedGen);
    }
  }

  public removeAttachment(scopeKey: string, attachmentId: string): void {
    const cur = this.stateByScope.get(scopeKey);
    if (cur === undefined || cur.stagedAttachments.length === 0) {
      return;
    }
    const next: ComposerAttachmentItem[] = [];
    const removed: ComposerAttachmentItem[] = [];
    for (let i = 0; i < cur.stagedAttachments.length; i++) {
      const att = cur.stagedAttachments[i];
      if (att.id === attachmentId) {
        removed.push(att);
      } else {
        next.push(att);
      }
    }
    if (removed.length === 0) {
      return;
    }
    this.stateByScope.set(
      scopeKey,
      patchSideQuestionState(cur, { stagedAttachments: next })
    );
    this.cleanupTempPreviews(removed);
    this.revision += 1;
    this.host.triggerHapticPreset('selection');
  }

  public hydrateAndWarm(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): void {
    const bridgeRef = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridgeRef === null || cleanHost.length === 0) {
      return;
    }
    const cleanAgent = agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null;
    const effectiveScopeKey = scopeKey.trim().length > 0
      ? scopeKey.trim()
      : this.host.getSidePanelStore().scopeKeyFor(cleanHost, cleanAgent);
    const effectiveCwd = nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~';
    const currentSnapshot = this.getState(effectiveScopeKey, cleanHost, cleanAgent, effectiveCwd);
    const removalEpoch = this.host.getHostRemovalEpoch(cleanHost);
    const initialSnap = this.stateByScope.get(effectiveScopeKey);
    const expectedGen = initialSnap !== undefined ? initialSnap.generation : 0;

    bridgeRef.getSideQuestionThreadJson(cleanHost, cleanAgent, effectiveCwd)
      .then((raw: string | null): void => {
        if (
          raw === null ||
          raw.length === 0 ||
          this.host.getBridge() !== bridgeRef ||
          this.host.getHostRemovalEpoch(cleanHost) !== removalEpoch
        ) {
          return;
        }
        const latestSnap = this.stateByScope.get(effectiveScopeKey);
        if (latestSnap !== undefined && latestSnap.generation !== expectedGen) {
          return;
        }
        try {
          const parsed = JSON.parse(raw) as SideQuestionThreadDto;
          const items: OrbitSideQuestionEntryItem[] = [];
          for (let i = 0; i < parsed.entries.length; i++) {
            const e: SideQuestionEntryDto = parsed.entries[i];
            const blocks: string[] = [];
            if (e.write_blocks !== undefined) {
              for (let j = 0; j < e.write_blocks.length; j++) {
                blocks.push(`${e.write_blocks[j].tool_name}: ${e.write_blocks[j].reason}`);
              }
            }
            items.push({
              id: e.entry_id,
              question: e.question,
              answer: e.answer,
              thinking: e.thinking !== undefined && e.thinking !== null ? e.thinking : '',
              error: e.error ?? '',
              streaming: e.status === 'streaming',
              cancelled: e.status === 'cancelled',
              strategy: e.strategy ?? (parsed.strategy ?? ''),
              provider: e.provider,
              model: e.model ?? null,
              steps: e.steps !== undefined ? e.steps.slice() : [],
              writeBlocks: blocks,
              attachments: fromDtoSideAttachments(e.entry_id, e.attachments)
            });
          }
          const cur = this.getState(effectiveScopeKey, cleanHost, cleanAgent, effectiveCwd);
          const merged: OrbitSideQuestionEntryItem[] = items.slice();
          for (let i = 0; i < cur.entries.length; i++) {
            const local = cur.entries[i];
            if (local.streaming && !merged.some((x: OrbitSideQuestionEntryItem): boolean => x.id === local.id)) {
              merged.push(local);
            }
          }
          const lastItem = merged.length > 0 ? merged[merged.length - 1] : null;
          const nextProvider =
            !cur.hasModelOverride && parsed.provider.trim().length > 0
              ? parsed.provider.trim()
              : cur.provider;
          const nextModel =
            !cur.hasModelOverride && parsed.model !== undefined && parsed.model !== null && parsed.model.trim().length > 0
              ? parsed.model.trim()
              : cur.model;
          const nextEffort =
            !cur.hasModelOverride && parsed.effort !== undefined && parsed.effort !== null && parsed.effort.trim().length > 0
              ? parsed.effort.trim()
              : cur.effort;
          this.stateByScope.set(
            effectiveScopeKey,
            patchSideQuestionState(cur, {
              hostId: cleanHost,
              agentId: cleanAgent,
              cwd: effectiveCwd,
              provider: nextProvider,
              model: nextModel,
              effort: nextEffort,
              prompt: lastItem !== null ? lastItem.question : cur.prompt,
              answer: lastItem !== null ? lastItem.answer : cur.answer,
              error: lastItem !== null ? lastItem.error : cur.error,
              cancelled: lastItem !== null ? lastItem.cancelled : cur.cancelled,
              strategy: parsed.strategy ?? cur.strategy,
              entries: merged
            })
          );
          this.revision += 1;
        } catch (parseErr) {
          orbitLogWarn('OrbitSideQuestion', 'getSideQuestionThreadJson parse failed', parseErr as Object);
        }
      })
      .catch((_err: Object): void => {
        // Best-effort hydration for upgraded daemons
      });

    this.warmSideSessionBestEffort(currentSnapshot);
  }

  public cancel(scopeKey: string): void {
    const cur = this.stateByScope.get(scopeKey);
    if (cur === undefined || !cur.streaming) {
      return;
    }
    if (cur.requestToken > 0) {
      this.flushPendingDeltaForToken(cur.requestToken);
      this.activeScopeByToken.delete(cur.requestToken);
    }
    const latest = this.stateByScope.get(scopeKey) ?? cur;
    this.cancelRemoteIfStreaming(latest);
    const nextEntries: OrbitSideQuestionEntryItem[] = [];
    for (let i = 0; i < latest.entries.length; i++) {
      const e = latest.entries[i];
      if (e.streaming) {
        nextEntries.push({
          id: e.id,
          question: e.question,
          answer: e.answer,
          thinking: e.thinking,
          error: '',
          streaming: false,
          cancelled: true,
          strategy: e.strategy,
          provider: e.provider,
          model: e.model,
          steps: e.steps,
          writeBlocks: e.writeBlocks,
          attachments: e.attachments
        });
      } else {
        nextEntries.push(e);
      }
    }
    this.stateByScope.set(
      scopeKey,
      patchSideQuestionState(latest, {
        error: '',
        streaming: false,
        cancelled: true,
        entries: nextEntries,
        requestId: '',
        requestToken: 0,
        generation: latest.generation + 1
      })
    );
    this.revision += 1;
  }

  public hostSupportsRichSideSessions(hostId: string): boolean {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return false;
    }
    const hosts = this.host.getHosts();
    const card = hosts.find((h: HostCardDto): boolean => h.host_id === clean);
    return card !== undefined && card.supports_rich_side_sessions === true;
  }

  public async promoteToSession(scopeKey: string, useWorktree: boolean): Promise<void> {
    if (this.promoting) {
      return;
    }
    const bridge = this.host.getBridge();
    if (bridge === null) {
      this.host.showToast('Native core unavailable', true);
      return;
    }
    const cur = this.stateByScope.get(scopeKey);
    const hostId = cur !== undefined && cur.hostId.length > 0 ? cur.hostId : this.host.getSelectedHostId();
    const agentId = cur !== undefined
      ? cur.agentId
      : (this.host.isNewSessionDraft() || this.host.getSelectedAgentId().length === 0
        ? null
        : this.host.getSelectedAgentId());
    const cwd = cur !== undefined && cur.cwd.length > 0 ? cur.cwd : this.host.getActiveCwd();
    if (hostId.length === 0) {
      this.host.showToast('Connect an Orbit host first', true);
      return;
    }
    const req: PromoteSideQuestionRequestDto = {
      host_id: hostId,
      agent_id: agentId,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      target: useWorktree
        ? { kind: 'new_worktree', branch: null, base_ref: null }
        : { kind: 'same_directory' },
      title: null,
      initial_prompt: null
    };
    this.promoting = true;
    try {
      const raw = await bridge.promoteSideQuestionToSessionJson(JSON.stringify(req));
      const res = JSON.parse(raw) as ForkAgentResultDto;
      if (this.host.getSelectedHostId() !== hostId) {
        return;
      }
      this.host.reloadHostAfterPromote(hostId);
      if (res.agent !== undefined && res.agent.agent_id.length > 0) {
        this.host.selectAgentAfterPromote(res.agent.agent_id);
      }
      this.host.showToast(
        useWorktree ? 'Promoted in new Git worktree' : 'Promoted to session',
        false
      );
      this.host.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitSideQuestion', 'promoteSideQuestionToSessionJson failed', err as Object);
      if (this.host.getSelectedHostId() === hostId) {
        this.host.showToast((err as Error).message || 'Promote failed', true);
      }
    } finally {
      this.promoting = false;
    }
  }

  public setDraft(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    draft: string
  ): void {
    const cur = this.getState(scopeKey, hostId, agentId, cwd);
    if (cur.draft === draft && this.stateByScope.has(scopeKey)) {
      return;
    }
    this.stateByScope.set(
      scopeKey,
      patchSideQuestionState(cur, {
        hostId: hostId,
        agentId: agentId,
        cwd: cwd,
        draft: draft
      })
    );
    this.revision += 1;
  }

  public clear(scopeKey: string): void {
    const cur = this.stateByScope.get(scopeKey);
    if (cur === undefined) {
      return;
    }
    if (cur.requestToken > 0) {
      this.clearPendingDeltaForToken(cur.requestToken);
      this.activeScopeByToken.delete(cur.requestToken);
    }
    this.cancelRemoteIfStreaming(cur);
    const bridge = this.host.getBridge();
    if (bridge !== null && cur.hostId.length > 0) {
      const effectiveCwd = nonBlankPath(cur.cwd).length > 0 ? nonBlankPath(cur.cwd) : '~';
      bridge.resetSideQuestionThread(cur.hostId, cur.agentId, effectiveCwd, true)
        .catch((_err: Object): void => {});
    }
    const toCleanup: ComposerAttachmentItem[] = cur.stagedAttachments.slice();
    for (let i = 0; i < cur.entries.length; i++) {
      const entryAtts = cur.entries[i].attachments;
      for (let j = 0; j < entryAtts.length; j++) {
        toCleanup.push(entryAtts[j]);
      }
    }
    this.stagingCountByScope.delete(scopeKey);
    this.stateByScope.set(
      scopeKey,
      patchSideQuestionState(cur, {
        draft: '',
        stagedAttachments: [],
        isStagingAttachment: false,
        attachmentGeneration: cur.attachmentGeneration + 1,
        prompt: '',
        answer: '',
        error: '',
        streaming: false,
        cancelled: false,
        strategy: '',
        entries: [],
        requestId: '',
        requestToken: 0,
        generation: cur.generation + 1
      })
    );
    this.cleanupTempPreviews(toCleanup);
    this.revision += 1;
  }

  public revoke(scopeKey: string): void {
    const cleanScope = scopeKey.trim();
    if (cleanScope.length === 0) {
      return;
    }
    const cur = this.stateByScope.get(cleanScope);
    const toCleanup: ComposerAttachmentItem[] = [];
    if (cur !== undefined) {
      if (cur.requestToken > 0) {
        this.clearPendingDeltaForToken(cur.requestToken);
        this.activeScopeByToken.delete(cur.requestToken);
      }
      this.cancelRemoteIfStreaming(cur);
      for (let i = 0; i < cur.stagedAttachments.length; i++) {
        toCleanup.push(cur.stagedAttachments[i]);
      }
      for (let i = 0; i < cur.entries.length; i++) {
        const entryAtts = cur.entries[i].attachments;
        for (let j = 0; j < entryAtts.length; j++) {
          toCleanup.push(entryAtts[j]);
        }
      }
    }
    this.stagingCountByScope.delete(cleanScope);
    const staleTokens: number[] = [];
    this.activeScopeByToken.forEach((ownerKey: string, tok: number): void => {
      if (ownerKey === cleanScope) {
        staleTokens.push(tok);
      }
    });
    for (let i = 0; i < staleTokens.length; i++) {
      this.clearPendingDeltaForToken(staleTokens[i]);
      this.activeScopeByToken.delete(staleTokens[i]);
    }
    if (this.stateByScope.delete(cleanScope)) {
      this.cleanupTempPreviews(toCleanup);
      this.revision += 1;
    }
  }

  public revokeForHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    const targetScopes: string[] = [];
    this.stateByScope.forEach((state: OrbitScopedSideQuestionState, sk: string): void => {
      if (state.hostId === cleanHost || sk === `draft::${cleanHost}` || sk.startsWith(`${cleanHost}::`)) {
        targetScopes.push(sk);
      }
    });
    for (let i = 0; i < targetScopes.length; i++) {
      this.revoke(targetScopes[i]);
    }
  }

  public remapScope(
    oldScopeKey: string,
    newScopeKey: string,
    newAgentId: string,
    newCwd?: string
  ): void {
    if (oldScopeKey === newScopeKey) {
      return;
    }
    const cur = this.stateByScope.get(oldScopeKey);
    if (cur === undefined) {
      return;
    }
    this.stateByScope.delete(oldScopeKey);
    const prevStagingCount = this.stagingCountByScope.get(oldScopeKey);
    if (prevStagingCount !== undefined) {
      this.stagingCountByScope.delete(oldScopeKey);
    }
    if (!this.stateByScope.has(newScopeKey)) {
      if (prevStagingCount !== undefined) {
        this.stagingCountByScope.set(newScopeKey, prevStagingCount);
      }
      this.stateByScope.set(
        newScopeKey,
        patchSideQuestionState(cur, {
          scopeKey: newScopeKey,
          agentId: newAgentId,
          cwd: newCwd !== undefined && newCwd.length > 0 ? newCwd : cur.cwd
        })
      );
      if (cur.requestToken > 0 && this.activeScopeByToken.get(cur.requestToken) === oldScopeKey) {
        this.activeScopeByToken.set(cur.requestToken, newScopeKey);
      }
      this.revision += 1;
    } else if (cur.requestToken > 0) {
      this.clearPendingDeltaForToken(cur.requestToken);
      this.activeScopeByToken.delete(cur.requestToken);
      this.cancelRemoteIfStreaming(cur);
    }
  }

  public evictInactiveOnMemoryPressure(activeScopeKey: string): void {
    if (evictInactiveSideQuestions(this.stateByScope, activeScopeKey) > 0) {
      this.revision += 1;
    }
  }

  public submitFromComposer(question: string): string {
    const tuple = this.host.resolveCurrentScopeTuple();
    const hostId = tuple[0];
    const rootAgentId = tuple[1];
    const cwd = tuple[2];
    if (hostId.length === 0) {
      return '';
    }
    const sidePanelStore = this.host.getSidePanelStore();
    const scopeKey = sidePanelStore.scopeKeyFor(hostId, rootAgentId);
    const sideTab = this.buildSideQuestionTab(scopeKey, hostId, rootAgentId, cwd);
    sidePanelStore.openTabInScope(scopeKey, sideTab, { source: 'auto', activate: true });
    const cleanQ = question.trim();
    if (cleanQ.length === 0) {
      return '';
    }
    const modelSnap: [string, string | null] = [
      this.host.getComposerProvider(),
      this.host.getComposerModel().trim().length > 0 ? this.host.getComposerModel().trim() : null
    ];
    return this.submit(scopeKey, hostId, rootAgentId, cwd, cleanQ, 'auto', modelSnap);
  }

  public submit(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    question: string,
    source: 'user' | 'auto' = 'user',
    modelSnapshot?: [string, string | null]
  ): string {
    const cleanHost = hostId.trim();
    const sidePanelStore = this.host.getSidePanelStore();
    const cleanAgent = agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null;
    const effectiveScopeKey = scopeKey.trim().length > 0
      ? scopeKey.trim()
      : sidePanelStore.scopeKeyFor(cleanHost, cleanAgent);
    const prev = this.getState(effectiveScopeKey, cleanHost, cleanAgent, cwd);
    const submittedAttachments = prev.stagedAttachments.slice();
    const rawCleanQ = question.trim();
    const cleanQ =
      rawCleanQ.length > 0
        ? rawCleanQ
        : (submittedAttachments.length > 0 ? 'Inspect attached files' : '');
    if (cleanHost.length === 0 || cleanQ.length === 0) {
      return '';
    }
    if (prev.requestToken > 0) {
      this.clearPendingDeltaForToken(prev.requestToken);
      this.activeScopeByToken.delete(prev.requestToken);
    }
    // Cancel any active remote stream being superseded so it never leaks tokens/bandwidth.
    this.cancelRemoteIfStreaming(prev);

    const nextGen = prev.generation + 1;
    const requestToken = this.allocateToken();
    let effectiveProvider = prev.provider;
    let effectiveModel = prev.model;
    let effectiveEffort = prev.effort;
    let effectiveFastMode = prev.fastMode;
    if (modelSnapshot !== undefined && !prev.hasModelOverride) {
      effectiveProvider = modelSnapshot[0];
      effectiveModel = modelSnapshot[1];
      effectiveEffort = this.host.getComposerEffort().trim();
      effectiveFastMode = this.host.getComposerFastMode();
    } else if (effectiveProvider.trim().length === 0) {
      const defaults = this.host.resolveExecutionDefaultsForScope(cleanHost, cleanAgent);
      effectiveProvider = defaults[0];
      effectiveModel = defaults[1];
      effectiveEffort = defaults[2];
      effectiveFastMode = defaults[3];
    }
    const sideTab = this.buildSideQuestionTab(effectiveScopeKey, cleanHost, cleanAgent, cwd);
    const bridge = this.host.getBridge();

    if (bridge === null) {
      const errEntry: OrbitSideQuestionEntryItem = {
        id: `sq_${Date.now()}_${nextGen}`,
        question: cleanQ,
        answer: '',
        thinking: '',
        error: 'Native core unavailable',
        streaming: false,
        cancelled: false,
        strategy: '',
        provider: effectiveProvider,
        model: effectiveModel,
        steps: [],
        writeBlocks: [],
        attachments: submittedAttachments
      };
      this.stateByScope.set(
        effectiveScopeKey,
        patchSideQuestionState(prev, {
          hostId: cleanHost,
          agentId: cleanAgent,
          cwd: cwd,
          provider: effectiveProvider,
          model: effectiveModel,
          effort: effectiveEffort,
          fastMode: effectiveFastMode,
          draft: '',
          stagedAttachments: [],
          prompt: cleanQ,
          answer: '',
          error: 'Native core unavailable',
          streaming: false,
          cancelled: false,
          entries: prev.entries.concat([errEntry]),
          requestId: '',
          requestToken: 0,
          generation: nextGen
        })
      );
      this.revision += 1;
      return '';
    }

    const entryId = `sq_${Date.now()}_${requestToken}`;
    const pendingEntry: OrbitSideQuestionEntryItem = {
      id: entryId,
      question: cleanQ,
      answer: '',
      thinking: '',
      error: '',
      streaming: true,
      cancelled: false,
      strategy: prev.strategy,
      provider: effectiveProvider,
      model: effectiveModel,
      steps: [],
      writeBlocks: [],
      attachments: submittedAttachments
    };

    this.stateByScope.set(
      effectiveScopeKey,
      patchSideQuestionState(prev, {
        hostId: cleanHost,
        agentId: cleanAgent,
        cwd: cwd,
        provider: effectiveProvider,
        model: effectiveModel,
        effort: effectiveEffort,
        fastMode: effectiveFastMode,
        draft: '',
        stagedAttachments: [],
        prompt: cleanQ,
        answer: '',
        error: '',
        streaming: true,
        cancelled: false,
        entries: prev.entries.concat([pendingEntry]),
        requestId: '',
        requestToken: requestToken,
        generation: nextGen
      })
    );
    this.activeScopeByToken.set(requestToken, effectiveScopeKey);
    this.revision += 1;

    const supportsRich = this.hostSupportsRichSideSessions(cleanHost);
    let ctxSummary = '';
    if (!supportsRich && cleanAgent !== null) {
      try {
        ctxSummary = bridge.buildSideQuestionContext(cleanHost, cleanAgent, 4000);
      } catch (_err) {
        ctxSummary = '';
      }
    }
    const wireAttachments = toWireSideAttachments(submittedAttachments);
    const req: AskSideQuestionRequestDto = {
      host_id: cleanHost,
      agent_id: cleanAgent,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      provider: effectiveProvider,
      model: effectiveModel,
      effort: effectiveEffort.trim().length > 0 ? effectiveEffort.trim() : null,
      fast_mode: prev.hasModelOverride ? effectiveFastMode : (effectiveFastMode ? true : null),
      question: cleanQ,
      context_summary: ctxSummary.length > 0 ? ctxSummary : null,
      attachments: wireAttachments.length > 0 ? wireAttachments : undefined,
      entry_id: entryId
    };

    const mutateEntry = (
      mutator: (entry: OrbitSideQuestionEntryItem) => OrbitSideQuestionEntryItem,
      finished: boolean,
      strategyOverride?: string
    ): void => {
      this.flushPendingDeltaForToken(requestToken);
      const ownerScopeKey = this.activeScopeByToken.get(requestToken);
      if (ownerScopeKey === undefined) {
        return;
      }
      const current = this.stateByScope.get(ownerScopeKey);
      if (current === undefined || current.requestToken !== requestToken) {
        this.activeScopeByToken.delete(requestToken);
        return;
      }
      if (finished) {
        this.activeScopeByToken.delete(requestToken);
      }
      const nextEntries: OrbitSideQuestionEntryItem[] = [];
      let latestTarget: OrbitSideQuestionEntryItem | null = null;
      for (let i = 0; i < current.entries.length; i++) {
        const item = current.entries[i];
        if (item.id === entryId) {
          const updatedItem = mutator(item);
          latestTarget = updatedItem;
          nextEntries.push(updatedItem);
        } else {
          nextEntries.push(item);
        }
      }
      const nextAnswer = latestTarget !== null ? latestTarget.answer : current.answer;
      const nextErr = latestTarget !== null ? latestTarget.error : current.error;
      const nextCancelled = latestTarget !== null ? latestTarget.cancelled : current.cancelled;
      const nextStrategy = strategyOverride !== undefined && strategyOverride.length > 0
        ? strategyOverride
        : current.strategy;
      this.stateByScope.set(
        ownerScopeKey,
        patchSideQuestionState(current, {
          answer: nextAnswer,
          error: nextErr,
          streaming: finished ? false : current.streaming,
          cancelled: nextCancelled,
          strategy: nextStrategy,
          entries: nextEntries,
          requestToken: finished ? 0 : current.requestToken
        })
      );
      this.revision += 1;

      if (finished) {
        const ownerTab = this.buildSideQuestionTab(
          ownerScopeKey,
          current.hostId,
          current.agentId,
          current.cwd
        );
        sidePanelStore.openTabInScope(ownerScopeKey, ownerTab, { source: 'auto', activate: false });
      }
    };

    const applyUpdate = (
      deltaText: string,
      fullText: string | null,
      errMsg: string | null,
      finished: boolean,
      cancelled: boolean = false
    ): void => {
      if (!finished && fullText === null && errMsg === null && !cancelled && deltaText.length > 0) {
        this.enqueueDeltaForToken(requestToken, entryId, deltaText, '');
        return;
      }
      mutateEntry((item: OrbitSideQuestionEntryItem): OrbitSideQuestionEntryItem => {
        const nextAnswer = fullText !== null && fullText.length > 0
          ? fullText
          : (deltaText.length > 0 ? `${item.answer}${deltaText}` : item.answer);
        const nextErr = cancelled ? '' : (errMsg !== null && errMsg.length > 0 ? errMsg : item.error);
        return {
          id: item.id,
          question: item.question,
          answer: nextAnswer,
          thinking: item.thinking,
          error: nextErr,
          streaming: finished ? false : item.streaming,
          cancelled: cancelled ? true : item.cancelled,
          strategy: item.strategy,
          provider: item.provider,
          model: item.model,
          steps: item.steps,
          writeBlocks: item.writeBlocks,
          attachments: item.attachments
        };
      }, finished);
    };

    if (source === 'user') {
      const currentOwner = this.activeScopeByToken.get(requestToken) ?? effectiveScopeKey;
      const currentState = this.stateByScope.get(currentOwner);
      const tabToOpen = currentState !== undefined
        ? this.buildSideQuestionTab(currentOwner, currentState.hostId, currentState.agentId, currentState.cwd)
        : sideTab;
      sidePanelStore.openTabInScope(currentOwner, tabToOpen, { source: 'user', activate: true });
    }

    const onSideEvent = (err: Error | null, eventJson: string): void => {
      if (err !== null && err !== undefined) {
        applyUpdate('', null, err.message || 'Side question failed', true);
        return;
      }
      if (eventJson === undefined || eventJson === null || eventJson.length === 0) {
        return;
      }
      try {
        const ev = JSON.parse(eventJson) as SideQuestionEnvelopeDto;
        if (ev.kind === 'session_meta') {
          const strat = ev.strategy ?? '';
          mutateEntry((item: OrbitSideQuestionEntryItem): OrbitSideQuestionEntryItem => ({
            id: item.id,
            question: item.question,
            answer: item.answer,
            thinking: item.thinking,
            error: item.error,
            streaming: item.streaming,
            cancelled: item.cancelled,
            strategy: strat.length > 0 ? strat : item.strategy,
            provider: item.provider,
            model: item.model,
            steps: item.steps,
            writeBlocks: item.writeBlocks,
            attachments: item.attachments
          }), false, strat);
        } else if (ev.kind === 'thinking_delta') {
          const thinkDelta = ev.text_delta ?? '';
          if (thinkDelta.length > 0) {
            this.enqueueDeltaForToken(requestToken, entryId, '', thinkDelta);
          }
        } else if ((ev.kind === 'step_started' || ev.kind === 'step_updated') && ev.step !== undefined) {
          const stepItem: SideQuestionStepDto = ev.step;
          mutateEntry((item: OrbitSideQuestionEntryItem): OrbitSideQuestionEntryItem => {
            const nextSteps: SideQuestionStepDto[] = [];
            let replaced = false;
            for (let i = 0; i < item.steps.length; i++) {
              if (item.steps[i].step_id === stepItem.step_id) {
                nextSteps.push(stepItem);
                replaced = true;
              } else {
                nextSteps.push(item.steps[i]);
              }
            }
            if (!replaced) {
              nextSteps.push(stepItem);
            }
            return {
              id: item.id,
              question: item.question,
              answer: item.answer,
              thinking: item.thinking,
              error: item.error,
              streaming: item.streaming,
              cancelled: item.cancelled,
              strategy: item.strategy,
              provider: item.provider,
              model: item.model,
              steps: nextSteps,
              writeBlocks: item.writeBlocks,
              attachments: item.attachments
            };
          }, false);
        } else if (ev.kind === 'write_blocked' && ev.notice !== undefined) {
          const msg = `${ev.notice.tool_name}: ${ev.notice.reason}`;
          mutateEntry((item: OrbitSideQuestionEntryItem): OrbitSideQuestionEntryItem => {
            const nextBlocks = item.writeBlocks.includes(msg)
              ? item.writeBlocks
              : item.writeBlocks.concat([msg]);
            return {
              id: item.id,
              question: item.question,
              answer: item.answer,
              thinking: item.thinking,
              error: item.error,
              streaming: item.streaming,
              cancelled: item.cancelled,
              strategy: item.strategy,
              provider: item.provider,
              model: item.model,
              steps: item.steps,
              writeBlocks: nextBlocks,
              attachments: item.attachments
            };
          }, false);
        } else if (ev.kind === 'blocks') {
          // Streamed prose/steps cover display cleanly on HarmonyOS.
        } else if (ev.Delta !== undefined) {
          applyUpdate(ev.Delta.text_delta ?? '', null, null, false);
        } else if (ev.Done !== undefined) {
          applyUpdate('', ev.Done.full_text ?? '', ev.Done.error ?? '', true, ev.Done.cancelled === true);
        } else {
          const delta = ev.text_delta ?? '';
          const hasFull = ev.full_text !== undefined && ev.full_text !== null;
          const hasErr = ev.error !== undefined && ev.error !== null && ev.error.length > 0;
          const isDone = hasFull || hasErr || ev.kind === 'done';
          applyUpdate(
            delta,
            hasFull ? (ev.full_text ?? '') : null,
            hasErr ? (ev.error ?? '') : null,
            isDone,
            ev.cancelled === true
          );
        }
      } catch (parseErr) {
        orbitLogWarn('OrbitSideQuestion', 'event parse failed', parseErr as Object);
      }
    };

    try {
      bridge.askSideQuestionAsync(JSON.stringify(req), onSideEvent).then((reqId: string): void => {
        if (reqId === undefined || reqId === null || reqId.trim().length === 0) {
          applyUpdate('', null, 'Unable to start side question on this host', true);
          return;
        }
        const ownerScopeKey = this.activeScopeByToken.get(requestToken);
        if (ownerScopeKey === undefined) {
          bridge.cancelSideQuestion(cleanHost, reqId).catch((_cancelErr: Object): void => {});
          return;
        }
        const latest = this.stateByScope.get(ownerScopeKey);
        if (latest !== undefined && latest.requestToken === requestToken) {
          latest.requestId = reqId;
          this.revision += 1;
        } else {
          bridge.cancelSideQuestion(cleanHost, reqId).catch((_cancelErr: Object): void => {});
        }
      }).catch((err: Object): void => {
        orbitLogWarn('OrbitSideQuestion', 'submit failed', err);
        const msg = (err as Error).message;
        applyUpdate('', null, msg !== undefined && msg.length > 0 ? msg : 'Side question failed', true);
      });
      return entryId;
    } catch (err) {
      orbitLogWarn('OrbitSideQuestion', 'submit failed', err as Object);
      applyUpdate('', null, (err as Error).message || 'Side question failed', true);
      return '';
    }
  }

  public dispose(): void {
    this.pendingDeltaByToken.forEach((buf: PendingDeltaBuffer): void => {
      if (buf.timerId !== -1) {
        clearTimeout(buf.timerId);
      }
    });
    this.pendingDeltaByToken.clear();
    this.activeScopeByToken.clear();
    this.stagingCountByScope.clear();
    this.stateByScope.clear();
  }
}
