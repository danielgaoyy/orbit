/**
 * Scoped Side Question (`/btw`) domain store.
 *
 * Owns per-scope thread state, streaming token coalescing (33ms cadence so high-frequency token
 * streams never clone entry arrays at 60-150Hz), remote cancellation on supersede/revoke/clear,
 * optimistic scope remapping, and promotion to a standalone session.
 */

import { OrbitCoreBridge } from '../OrbitCoreBridge';
import { orbitLogWarn } from '../OrbitLogger';
import { OrbitHapticPreset } from '../OrbitDeviceBridge';
import {
  AskSideQuestionRequestDto,
  ForkAgentResultDto,
  HostCardDto,
  PromoteSideQuestionRequestDto,
  SideQuestionEntryDto,
  SideQuestionStepDto,
  SideQuestionThreadDto,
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
  timerId: number;
}

export interface OrbitSideQuestionHost {
  getBridge(): OrbitCoreBridge | null;
  getSidePanelStore(): OrbitSidePanelStore;
  getSelectedHostId(): string;
  getSelectedAgentId(): string;
  isNewSessionDraft(): boolean;
  getActiveCwd(): string;
  getComposerProvider(): string;
  getComposerModel(): string;
  getHosts(): HostCardDto[];
  getHostRemovalEpoch(hostId: string): number;
  resolveCurrentScopeTuple(): [string, string | null, string];
  resolveModelSnapshotForScope(hostId: string, agentId: string | null): [string, string | null];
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
  private tokenSeq: number = 0;
  private promoting: boolean = false;

  constructor(host: OrbitSideQuestionHost) {
    this.host = host;
  }

  private allocateToken(): number {
    this.tokenSeq += 1;
    return this.tokenSeq;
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
    if (pending.text.length === 0) {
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
    const entryId = pending.entryId;
    const nextEntries: OrbitSideQuestionEntryItem[] = [];
    let latestAnswer = current.answer;
    for (let i = 0; i < current.entries.length; i++) {
      const item = current.entries[i];
      if (item.id === entryId) {
        const nextAnswer = `${item.answer}${deltaText}`;
        latestAnswer = nextAnswer;
        nextEntries.push({
          id: item.id,
          question: item.question,
          answer: nextAnswer,
          error: item.error,
          streaming: item.streaming,
          cancelled: item.cancelled,
          strategy: item.strategy,
          steps: item.steps,
          writeBlocks: item.writeBlocks
        });
      } else {
        nextEntries.push(item);
      }
    }
    this.stateByScope.set(ownerScopeKey, {
      scopeKey: current.scopeKey,
      hostId: current.hostId,
      agentId: current.agentId,
      cwd: current.cwd,
      provider: current.provider,
      model: current.model,
      draft: current.draft,
      prompt: current.prompt,
      answer: latestAnswer,
      error: current.error,
      streaming: current.streaming,
      cancelled: current.cancelled,
      strategy: current.strategy,
      entries: nextEntries,
      requestId: current.requestId,
      requestToken: current.requestToken,
      generation: current.generation
    });
    this.revision += 1;
  }

  private enqueueDeltaForToken(token: number, entryId: string, deltaText: string): void {
    if (deltaText.length === 0) {
      return;
    }
    const existing = this.pendingDeltaByToken.get(token);
    if (existing !== undefined) {
      existing.text += deltaText;
      return;
    }
    const ownerScopeKey = this.activeScopeByToken.get(token) ?? '';
    const buf: PendingDeltaBuffer = {
      scopeKey: ownerScopeKey,
      entryId: entryId,
      text: deltaText,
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
    const modelSnap = this.host.resolveModelSnapshotForScope(hostId, agentId);
    return {
      scopeKey: scopeKey,
      hostId: hostId,
      agentId: agentId,
      cwd: cwd,
      provider: modelSnap[0],
      model: modelSnap[1],
      draft: '',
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
    const modelSnap = this.host.resolveModelSnapshotForScope(cleanHost, cleanAgent);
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
              error: e.error ?? '',
              streaming: e.status === 'streaming',
              cancelled: e.status === 'cancelled',
              strategy: e.strategy ?? (parsed.strategy ?? ''),
              steps: e.steps !== undefined ? e.steps.slice() : [],
              writeBlocks: blocks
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
          this.stateByScope.set(effectiveScopeKey, {
            scopeKey: effectiveScopeKey,
            hostId: cleanHost,
            agentId: cleanAgent,
            cwd: effectiveCwd,
            provider: cur.provider,
            model: cur.model,
            draft: cur.draft,
            prompt: lastItem !== null ? lastItem.question : cur.prompt,
            answer: lastItem !== null ? lastItem.answer : cur.answer,
            error: lastItem !== null ? lastItem.error : cur.error,
            streaming: cur.streaming,
            cancelled: lastItem !== null ? lastItem.cancelled : cur.cancelled,
            strategy: parsed.strategy ?? cur.strategy,
            entries: merged,
            requestId: cur.requestId,
            requestToken: cur.requestToken,
            generation: cur.generation
          });
          this.revision += 1;
        } catch (parseErr) {
          orbitLogWarn('OrbitSideQuestion', 'getSideQuestionThreadJson parse failed', parseErr as Object);
        }
      })
      .catch((_err: Object): void => {
        // Best-effort hydration for upgraded daemons
      });

    const warmReq: WarmSideSessionRequestDto = {
      host_id: cleanHost,
      agent_id: cleanAgent,
      cwd: effectiveCwd,
      provider: modelSnap[0],
      model: modelSnap[1]
    };
    bridgeRef.warmSideSessionJson(JSON.stringify(warmReq)).catch((_err: Object): void => {
      // Best-effort 0-token pre-warm
    });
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
          error: '',
          streaming: false,
          cancelled: true,
          strategy: e.strategy,
          steps: e.steps,
          writeBlocks: e.writeBlocks
        });
      } else {
        nextEntries.push(e);
      }
    }
    this.stateByScope.set(scopeKey, {
      scopeKey: latest.scopeKey,
      hostId: latest.hostId,
      agentId: latest.agentId,
      cwd: latest.cwd,
      provider: latest.provider,
      model: latest.model,
      draft: latest.draft,
      prompt: latest.prompt,
      answer: latest.answer,
      error: '',
      streaming: false,
      cancelled: true,
      strategy: latest.strategy,
      entries: nextEntries,
      requestId: '',
      requestToken: 0,
      generation: latest.generation + 1
    });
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
    this.stateByScope.set(scopeKey, {
      scopeKey: scopeKey,
      hostId: hostId,
      agentId: agentId,
      cwd: cwd,
      provider: cur.provider,
      model: cur.model,
      draft: draft,
      prompt: cur.prompt,
      answer: cur.answer,
      error: cur.error,
      streaming: cur.streaming,
      cancelled: cur.cancelled,
      strategy: cur.strategy,
      entries: cur.entries,
      requestId: cur.requestId,
      requestToken: cur.requestToken,
      generation: cur.generation
    });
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
    this.stateByScope.set(scopeKey, {
      scopeKey: cur.scopeKey,
      hostId: cur.hostId,
      agentId: cur.agentId,
      cwd: cur.cwd,
      provider: cur.provider,
      model: cur.model,
      draft: '',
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
    });
    this.revision += 1;
  }

  public revoke(scopeKey: string): void {
    const cleanScope = scopeKey.trim();
    if (cleanScope.length === 0) {
      return;
    }
    const cur = this.stateByScope.get(cleanScope);
    if (cur !== undefined) {
      if (cur.requestToken > 0) {
        this.clearPendingDeltaForToken(cur.requestToken);
        this.activeScopeByToken.delete(cur.requestToken);
      }
      this.cancelRemoteIfStreaming(cur);
    }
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
    if (!this.stateByScope.has(newScopeKey)) {
      this.stateByScope.set(newScopeKey, {
        scopeKey: newScopeKey,
        hostId: cur.hostId,
        agentId: newAgentId,
        cwd: newCwd !== undefined && newCwd.length > 0 ? newCwd : cur.cwd,
        provider: cur.provider,
        model: cur.model,
        draft: cur.draft,
        prompt: cur.prompt,
        answer: cur.answer,
        error: cur.error,
        streaming: cur.streaming,
        cancelled: cur.cancelled,
        strategy: cur.strategy,
        entries: cur.entries,
        requestId: cur.requestId,
        requestToken: cur.requestToken,
        generation: cur.generation
      });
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
    const cleanQ = question.trim();
    if (cleanHost.length === 0 || cleanQ.length === 0) {
      return '';
    }
    const sidePanelStore = this.host.getSidePanelStore();
    const cleanAgent = agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null;
    const effectiveScopeKey = scopeKey.trim().length > 0
      ? scopeKey.trim()
      : sidePanelStore.scopeKeyFor(cleanHost, cleanAgent);
    const prev = this.getState(effectiveScopeKey, cleanHost, cleanAgent, cwd);
    if (prev.requestToken > 0) {
      this.clearPendingDeltaForToken(prev.requestToken);
      this.activeScopeByToken.delete(prev.requestToken);
    }
    // Cancel any active remote stream being superseded so it never leaks tokens/bandwidth.
    this.cancelRemoteIfStreaming(prev);

    const nextGen = prev.generation + 1;
    const requestToken = this.allocateToken();
    const snapModel = modelSnapshot !== undefined
      ? modelSnapshot
      : this.host.resolveModelSnapshotForScope(cleanHost, cleanAgent);
    const sideTab = this.buildSideQuestionTab(effectiveScopeKey, cleanHost, cleanAgent, cwd);
    const bridge = this.host.getBridge();

    if (bridge === null) {
      const errEntry: OrbitSideQuestionEntryItem = {
        id: `sq_${Date.now()}_${nextGen}`,
        question: cleanQ,
        answer: '',
        error: 'Native core unavailable',
        streaming: false,
        cancelled: false,
        strategy: '',
        steps: [],
        writeBlocks: []
      };
      this.stateByScope.set(effectiveScopeKey, {
        scopeKey: effectiveScopeKey,
        hostId: cleanHost,
        agentId: cleanAgent,
        cwd: cwd,
        provider: snapModel[0],
        model: snapModel[1],
        draft: '',
        prompt: cleanQ,
        answer: '',
        error: 'Native core unavailable',
        streaming: false,
        cancelled: false,
        strategy: prev.strategy,
        entries: prev.entries.concat([errEntry]),
        requestId: '',
        requestToken: 0,
        generation: nextGen
      });
      this.revision += 1;
      return '';
    }

    const entryId = `sq_${Date.now()}_${requestToken}`;
    const pendingEntry: OrbitSideQuestionEntryItem = {
      id: entryId,
      question: cleanQ,
      answer: '',
      error: '',
      streaming: true,
      cancelled: false,
      strategy: prev.strategy,
      steps: [],
      writeBlocks: []
    };

    this.stateByScope.set(effectiveScopeKey, {
      scopeKey: effectiveScopeKey,
      hostId: cleanHost,
      agentId: cleanAgent,
      cwd: cwd,
      provider: snapModel[0],
      model: snapModel[1],
      draft: '',
      prompt: cleanQ,
      answer: '',
      error: '',
      streaming: true,
      cancelled: false,
      strategy: prev.strategy,
      entries: prev.entries.concat([pendingEntry]),
      requestId: '',
      requestToken: requestToken,
      generation: nextGen
    });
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
    const req: AskSideQuestionRequestDto = {
      host_id: cleanHost,
      agent_id: cleanAgent,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      provider: snapModel[0],
      model: snapModel[1],
      question: cleanQ,
      context_summary: ctxSummary.length > 0 ? ctxSummary : null,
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
      this.stateByScope.set(ownerScopeKey, {
        scopeKey: current.scopeKey,
        hostId: current.hostId,
        agentId: current.agentId,
        cwd: current.cwd,
        provider: current.provider,
        model: current.model,
        draft: current.draft,
        prompt: current.prompt,
        answer: nextAnswer,
        error: nextErr,
        streaming: finished ? false : current.streaming,
        cancelled: nextCancelled,
        strategy: nextStrategy,
        entries: nextEntries,
        requestId: current.requestId,
        requestToken: finished ? 0 : current.requestToken,
        generation: current.generation
      });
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
        this.enqueueDeltaForToken(requestToken, entryId, deltaText);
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
          error: nextErr,
          streaming: finished ? false : item.streaming,
          cancelled: cancelled ? true : item.cancelled,
          strategy: item.strategy,
          steps: item.steps,
          writeBlocks: item.writeBlocks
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
            error: item.error,
            streaming: item.streaming,
            cancelled: item.cancelled,
            strategy: strat.length > 0 ? strat : item.strategy,
            steps: item.steps,
            writeBlocks: item.writeBlocks
          }), false, strat);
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
              error: item.error,
              streaming: item.streaming,
              cancelled: item.cancelled,
              strategy: item.strategy,
              steps: nextSteps,
              writeBlocks: item.writeBlocks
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
              error: item.error,
              streaming: item.streaming,
              cancelled: item.cancelled,
              strategy: item.strategy,
              steps: item.steps,
              writeBlocks: nextBlocks
            };
          }, false);
        } else if (ev.kind === 'thinking_delta' || ev.kind === 'blocks') {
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
    this.stateByScope.clear();
  }
}
