import { LengthMetrics } from '@kit.ArkUI';
import {
  AgentCardDto,
  DevKeyItem,
  OrbitTerminalSlotViewState,
  RichBlockDto,
  TerminalRowDto,
  TerminalScreenDto,
  TerminalSpanDto,
  TerminalSummaryDto,
  WorkspaceEventRecordDto,
  applyTerminalScreenDelta,
  basenameOfPath,
  computeActiveWorkspaceConflicts,
  formatCompactRelativeTime,
  mergeBoardCasDraft,
  parsePeerHandleAliases,
  shortConflictFileLabel
} from '../../model/OrbitTypes';
import { writeClipboardText } from '../../model/OrbitDeviceBridge';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import {
  OrbitHarmonyStore,
  OrbitScopedBoardData,
  OrbitScopedBoardSaveOutcome
} from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  OrbitSidePanelTab,
  encodeSidePanelKeyTuple
} from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitInputModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitSpanMonoFont,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { RichMarkdownView } from '../stage/RichMarkdownView';
import {
  OrbitAgentListItem,
  mapAgentCardToListStatus,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveCompactAgentModelLabel
} from '../common/OrbitAgentListItem';


export interface OrbitScopedPeerRowProjection {
  peer: AgentCardDto;
  title: string;
  status: string;
  modelLabel: string;
  effortLabel: string;
  agentLabel: string;
  aliasesMeta: string;
  stableKey: string;
}


interface OrbitScopedBoardEventProjection {
  stableKey: string;
  summary: string;
  metaLine: string;
}

interface OrbitScopedBoardConflictProjection {
  stableKey: string;
  summary: string;
  fileLabel: string;
  rawFilePath: string | null;
}


@ComponentV2
export struct OrbitScopedBoardTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private subTab: string = 'board'; // 'board' | 'peers'
  @Local private editing: boolean = false;
  @Local private savingBoard: boolean = false;
  @Local private editingTargetKey: string = '';
  @Local private editBaseRevision: number = 0;
  @Local private boardDraft: string = '';
  @Local private boardData: OrbitScopedBoardData | null = null;
  @Local private parsedBoardBlocks: RichBlockDto[] = [];
  @Local private hasBoardContent: boolean = false;
  @Local private peerRows: OrbitScopedPeerRowProjection[] = [];
  @Local private conflictRows: OrbitScopedBoardConflictProjection[] = [];
  @Local private eventRows: OrbitScopedBoardEventProjection[] = [];
  @Local private casConflictRevision: number = 0;
  @Local private casConflictRemoteContent: string = '';
  @Local private showCasConflictDialog: boolean = false;
  @Local private peerHandleDraft: string = '';
  @Local private peerPromptDraft: string = '';
  @Local private boardCopiedFeedback: boolean = false;
  @Local private boardCopiedSymbolTrigger: number = 0;

  private lastTabIdentity: string = '';
  private lastPeerProjectionSig: string = '';
  private lastEventProjectionSig: string = '';
  private lastParsedBoardContent: string = '';
  private hasLastParsedBoardContent: boolean = false;
  private boardCopiedTimerId: number = -1;
  private boardSaveSeq: number = 0;
  private disposed: boolean = false;
  private readonly peerHandleInputMod: OrbitInputModifier = orbitInputSubhead(
    ORBIT_COLOR.fgPrimary,
    ORBIT_COLOR.fgMuted,
    ORBIT_COLOR.recessed
  );
  // Retained as @Local because ArkUI V2 @Monitor requires decorated path roots for store/fleetStore.
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  private get isRunningInCompactSheet(): boolean {
    if (this.compactSheetMode) {
      return true;
    }
    const shell = this.store.shellStore;
    return shell.breakpoint === 'sm' || !shell.resolveLayout(this.store.sidePanelStore.isOpen).sidePanelInline;
  }

  private tabIdentityKey(): string {
    const ws = this.tab.workspaceId !== undefined && this.tab.workspaceId !== null ? this.tab.workspaceId : '';
    const cwd = this.tab.cwd !== null ? this.tab.cwd : '';
    const ag = this.tab.agentId !== null ? this.tab.agentId : '';
    return encodeSidePanelKeyTuple(['board_tab', this.scopeKey, this.tab.tabId, this.tab.hostId, ws, cwd, ag]);
  }

  @Computed
  get isHostDetailLoading(): boolean {
    const host = this.tab.hostId.trim();
    return host.length > 0 && this.store.getScopedHostDetail(host) === null;
  }

  @Computed
  get hasVerifiedWorkspace(): boolean {
    return (
      this.boardData !== null &&
      this.boardData.workspaceVerified &&
      this.boardData.workspaceId.trim().length > 0
    );
  }

  @Computed
  get isSnapshotLoading(): boolean {
    return this.hasVerifiedWorkspace && this.boardData !== null && !this.boardData.snapshotLoaded;
  }

  @Computed
  get canEditBoard(): boolean {
    return this.hasVerifiedWorkspace && this.boardData !== null && this.boardData.snapshotLoaded;
  }

  @Computed
  get boardCasSupported(): boolean {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      // Keep reactive dependency on host capability updates
    }
    return this.store.isHostBoardCasSupported(this.tab.hostId);
  }

  private currentWorkspaceTargetKey(): string {
    if (!this.canEditBoard || this.boardData === null) {
      return '';
    }
    const wsId = this.boardData.workspaceId.trim();
    const hostId = this.tab.hostId.trim();
    if (hostId.length === 0 || wsId.length === 0) {
      return '';
    }
    return encodeSidePanelKeyTuple(['board_ws', hostId, wsId]);
  }

  private boardAutoRevalidate: OrbitAutoRevalidateController | null = null;

  private ensureBoardAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.boardAutoRevalidate === null) {
      this.boardAutoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `scoped_board:${this.tabIdentityKey()}`,
        focusCooldownMs: 10_000,
        pollIntervalMs: 30_000,
        maxPollTicks: 10,
        shouldSkip: (): boolean => this.disposed || this.editing,
        onRevalidate: async (): Promise<void> => {
          this.reloadBoard(true);
        }
      });
    }
    return this.boardAutoRevalidate;
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastTabIdentity = this.tabIdentityKey();
    if (this.tab.hostId.trim().length > 0) {
      this.store.ensureScopedHostDetailAsync(this.tab.hostId);
    }
    this.reloadBoard(true);
    const ctrl = this.ensureBoardAutoRevalidate();
    ctrl.markFresh();
    ctrl.setVisible(true);
  }

  aboutToDisappear(): void {
    this.boardAutoRevalidate?.dispose();
    this.boardAutoRevalidate = null;
    // R2-P1-1: Persist unfinished draft (content + original baseRevision) in Store so it
    // survives full component unmount/remount across side-panel tab switches.
    if (this.editing && this.editingTargetKey.length > 0) {
      this.store.setWorkspaceBoardDraft(this.editingTargetKey, this.boardDraft, this.editBaseRevision);
    }
    this.store.shellStore.setTextInputFocused(false);
    if (this.boardCopiedTimerId !== -1) {
      clearTimeout(this.boardCopiedTimerId);
      this.boardCopiedTimerId = -1;
    }
    this.disposed = true;
    this.boardSaveSeq += 1;
  }

  @Monitor('tab', 'scopeKey', 'store.panelDataRevision', 'fleetStore.hostDetailRevision')
  onBoardChanged(_mon: IMonitor): void {
    const nextIdentity = this.tabIdentityKey();
    if (nextIdentity !== this.lastTabIdentity) {
      // Persist unfinished draft WITH its original baseRevision strictly under its verified workspace key (P0-1 / R2-P1-1).
      if (this.editing && this.editingTargetKey.length > 0) {
        this.store.setWorkspaceBoardDraft(this.editingTargetKey, this.boardDraft, this.editBaseRevision);
      }
      this.lastTabIdentity = nextIdentity;
      this.boardSaveSeq += 1;
      this.savingBoard = false;
      this.editing = false;
      this.editingTargetKey = '';
      this.editBaseRevision = 0;
      this.boardDraft = '';
      this.casConflictRevision = 0;
      this.casConflictRemoteContent = '';
      this.showCasConflictDialog = false;
      this.peerHandleDraft = '';
      this.peerPromptDraft = '';
      this.boardCopiedFeedback = false;
      if (this.boardCopiedTimerId !== -1) {
        clearTimeout(this.boardCopiedTimerId);
        this.boardCopiedTimerId = -1;
      }
      this.boardData = null;
      this.parsedBoardBlocks = [];
      this.hasBoardContent = false;
      this.lastParsedBoardContent = '';
      this.hasLastParsedBoardContent = false;
      this.peerRows = [];
      this.lastPeerProjectionSig = '';
      this.conflictRows = [];
      this.eventRows = [];
      this.lastEventProjectionSig = '';
      if (this.tab.hostId.trim().length > 0) {
        this.store.ensureScopedHostDetailAsync(this.tab.hostId);
      }
      this.reloadBoard(true);
      return;
    }
    const prevVerified = this.hasVerifiedWorkspace;
    const prevSnapshotLoaded = this.boardData !== null && this.boardData.snapshotLoaded;
    this.reloadBoard(false);
    // Once host detail hydrates and verifies a workspace whose snapshot is not yet cached, fetch it automatically.
    if (!prevVerified && this.hasVerifiedWorkspace && !prevSnapshotLoaded && !this.canEditBoard) {
      this.reloadBoard(true);
    }
    // If verified workspace or loaded snapshot disappeared/changed underneath an active editor,
    // preserve the draft in Store before dropping out of edit mode cleanly.
    if (this.editing && (!this.canEditBoard || this.editingTargetKey !== this.currentWorkspaceTargetKey())) {
      if (this.editingTargetKey.length > 0) {
        this.store.setWorkspaceBoardDraft(this.editingTargetKey, this.boardDraft, this.editBaseRevision);
      }
      this.editing = false;
      this.editingTargetKey = '';
    }
  }

  private rebuildPeerRowsIfChanged(): void {
    const peers = this.boardData !== null ? this.boardData.peers : [];
    const hostId = this.tab.hostId.trim();
    const detailRev = this.fleetStore.hostDetailRevision;
    let sig = `${hostId}|${detailRev}|${peers.length}`;
    for (let i = 0; i < peers.length; i++) {
      const p = peers[i];
      const rawAliases = p.labels !== undefined && p.labels !== null ? (p.labels['orbit.handle_aliases'] ?? '') : '';
      sig += `|${p.agent_id}:${p.latest_seq}:${p.status.state}:${p.status_label}:${p.is_running}:${p.handle ?? ''}:${p.title}:${rawAliases}`;
    }
    if (sig === this.lastPeerProjectionSig) {
      return;
    }
    this.lastPeerProjectionSig = sig;
    const detail = this.store.getScopedHostDetail(hostId);
    const catalogs = detail !== null ? detail.provider_catalogs : [];
    const projected: OrbitScopedPeerRowProjection[] = [];
    for (let i = 0; i < peers.length; i++) {
      const peer = peers[i];
      const aliasesMeta = this.resolvePeerAliasesMeta(peer);
      projected.push({
        peer: peer,
        title: this.resolvePeerTitle(peer),
        status: mapAgentCardToListStatus(peer),
        modelLabel: resolveCompactAgentModelLabel(peer, catalogs),
        effortLabel: resolveAgentEffortDisplay(peer),
        agentLabel: resolveAgentFallbackLabel(peer),
        aliasesMeta: aliasesMeta,
        stableKey: `sbp_${hostId}_${peer.agent_id}_${peer.latest_seq}_${peer.handle ?? ''}_${aliasesMeta}`
      });
    }
    this.peerRows = projected;
  }

  private syncParsedBoardContent(): void {
    if (this.boardData === null) {
      if (this.hasLastParsedBoardContent || this.parsedBoardBlocks.length > 0 || this.hasBoardContent) {
        this.parsedBoardBlocks = [];
        this.hasBoardContent = false;
        this.lastParsedBoardContent = '';
        this.hasLastParsedBoardContent = false;
      }
      return;
    }
    const raw = this.boardData.content;
    if (this.hasLastParsedBoardContent && raw === this.lastParsedBoardContent) {
      return;
    }
    this.lastParsedBoardContent = raw;
    this.hasLastParsedBoardContent = true;
    const nonEmpty = raw.trim().length > 0;
    this.hasBoardContent = nonEmpty;
    this.parsedBoardBlocks = nonEmpty ? this.store.parseMarkdownBlocksForPreview(raw) : [];
  }

  private rebuildEventRowsIfChanged(): void {
    const wsId = this.boardData !== null ? this.boardData.workspaceId : '';
    const events: WorkspaceEventRecordDto[] = this.boardData !== null ? this.boardData.events : [];
    const peers: AgentCardDto[] = this.boardData !== null ? this.boardData.peers : [];
    const allIdle = peers.every(
      (ag: AgentCardDto): boolean => !ag.is_running && !ag.is_awaiting_permission && ag.has_pending_async_work !== true
    );
    const rootCwd = this.boardData !== null && this.boardData.workspace !== null
      ? this.boardData.workspace.cwd
      : (this.tab.cwd ?? '');
    const timeBucket = Math.floor(Date.now() / 30000);
    let sig = `${wsId}|${timeBucket}|${events.length}|${allIdle ? 1 : 0}`;
    for (let i = 0; i < events.length; i++) {
      const ev = events[i];
      sig += `|${ev.seq}:${ev.kind}:${ev.created_at}:${ev.agent_handle ?? ''}:${ev.summary.length}`;
    }
    if (sig === this.lastEventProjectionSig) {
      return;
    }
    this.lastEventProjectionSig = sig;
    const activeConflicts = computeActiveWorkspaceConflicts(events, 0, Date.now(), allIdle);
    const projectedConflicts: OrbitScopedBoardConflictProjection[] = [];
    const maxConflicts = Math.min(activeConflicts.length, 5);
    for (let i = 0; i < maxConflicts; i++) {
      const ev = activeConflicts[i];
      const rawFile = ev.file_path !== undefined && ev.file_path !== null && ev.file_path.trim().length > 0
        ? ev.file_path
        : null;
      projectedConflicts.push({
        stableKey: `sb_cf_${wsId}_${ev.seq}`,
        summary: ev.summary,
        fileLabel: rawFile !== null ? shortConflictFileLabel(rawFile, rootCwd) : '',
        rawFilePath: rawFile
      });
    }
    this.conflictRows = projectedConflicts;
    const projected: OrbitScopedBoardEventProjection[] = [];
    for (let i = 0; i < events.length; i++) {
      const ev = events[i];
      const handlePrefix = ev.agent_handle !== undefined && ev.agent_handle !== null
        ? `@${ev.agent_handle} · `
        : '';
      projected.push({
        stableKey: `sb_ev_${wsId}_${ev.seq}`,
        summary: ev.summary,
        metaLine: `${handlePrefix}${formatCompactRelativeTime(ev.created_at)}`
      });
    }
    this.eventRows = projected;
  }

  private reloadBoard(triggerRemote: boolean): void {
    if (this.tab.hostId.trim().length === 0) {
      this.boardData = null;
      this.parsedBoardBlocks = [];
      this.hasBoardContent = false;
      this.lastParsedBoardContent = '';
      this.hasLastParsedBoardContent = false;
      this.peerRows = [];
      this.lastPeerProjectionSig = '';
      this.conflictRows = [];
      this.eventRows = [];
      this.lastEventProjectionSig = '';
      return;
    }
    const wsId = (this.tab.workspaceId !== undefined && this.tab.workspaceId !== null)
      ? this.tab.workspaceId
      : '';
    this.boardData = this.store.loadScopedWorkspaceBoard(
      this.tab.hostId,
      this.tab.cwd ?? '',
      wsId,
      this.tab.agentId,
      triggerRemote
    );
    this.syncParsedBoardContent();
    this.rebuildPeerRowsIfChanged();
    this.rebuildEventRowsIfChanged();
  }

  private copyBoardContent(): void {
    if (this.boardData === null || this.boardData.content.length === 0) {
      return;
    }
    if (writeClipboardText(this.boardData.content)) {
      this.store.showToastResource($r('app.string.toast_copied_clipboard'), false);
      this.store.triggerHapticPreset('selection');
      this.boardCopiedFeedback = true;
      this.boardCopiedSymbolTrigger += 1;
      if (this.boardCopiedTimerId !== -1) {
        clearTimeout(this.boardCopiedTimerId);
      }
      this.boardCopiedTimerId = setTimeout((): void => {
        this.boardCopiedTimerId = -1;
        if (!this.disposed) {
          this.boardCopiedFeedback = false;
          this.boardCopiedSymbolTrigger += 1;
        }
      }, 1500);
    } else {
      this.store.showToastResource($r('app.string.toast_copy_failed'), true);
      this.store.triggerHapticPreset('warning');
    }
  }

  private beginEditing(): void {
    const targetKey = this.currentWorkspaceTargetKey();
    if (!this.canEditBoard || targetKey.length === 0 || this.boardData === null) {
      return;
    }
    const savedDraft = this.store.getWorkspaceBoardDraft(targetKey);
    if (savedDraft !== null) {
      // Preserve the draft's original baseRevision so remote updates made while away trigger CAS conflict (P0-1 / R2-P1-1).
      this.boardDraft = savedDraft.content;
      this.editBaseRevision = savedDraft.baseRevision;
    } else {
      this.boardDraft = this.boardData.content;
      this.editBaseRevision = this.boardData.revision;
    }
    this.editingTargetKey = targetKey;
    this.casConflictRevision = 0;
    this.casConflictRemoteContent = '';
    this.showCasConflictDialog = false;
    this.editing = true;
    this.store.sidePanelBoardDirty = this.boardDraft !== this.boardData.content;
    this.store.triggerHapticPreset('selection');
  }

  private async saveBoard(forceOverwrite: boolean = false): Promise<void> {
    const targetKey = this.currentWorkspaceTargetKey();
    if (
      !this.editing ||
      this.savingBoard ||
      !this.canEditBoard ||
      this.boardData === null ||
      targetKey.length === 0 ||
      this.editingTargetKey !== targetKey
    ) {
      return;
    }
    if (!forceOverwrite && !this.boardCasSupported) {
      this.store.showToastResource($r('app.string.board_cas_unsupported_toast'), true);
      this.store.triggerHapticPreset('warning');
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.boardSaveSeq += 1;
    const saveSeq = this.boardSaveSeq;
    const originIdentity = this.tabIdentityKey();
    const originHost = this.tab.hostId;
    const originWs = this.boardData.workspaceId;
    const originCwd = this.tab.cwd ?? '';
    const originAgentId = this.tab.agentId;
    const draftToSave = this.boardDraft;
    const baseRev = this.editBaseRevision;
    this.savingBoard = true;
    const res: OrbitScopedBoardSaveOutcome = await this.store.saveScopedWorkspaceBoardWithCas(
      originHost,
      originWs,
      draftToSave,
      baseRev,
      forceOverwrite,
      originCwd,
      originAgentId
    );
    if (this.disposed || saveSeq !== this.boardSaveSeq) {
      return;
    }
    // R2-P1-1: ALWAYS clear savingBoard for the active saveSeq BEFORE checking transient
    // snapshotLoaded/targetKey state so a brief snapshot flicker during save can NEVER deadlock UI.
    this.savingBoard = false;
    if (res.ok) {
      this.store.clearWorkspaceBoardDraft(targetKey);
    }
    if (
      originIdentity !== this.tabIdentityKey() ||
      targetKey !== this.currentWorkspaceTargetKey()
    ) {
      return;
    }
    if (res.conflict) {
      this.casConflictRevision = res.currentRevision;
      this.casConflictRemoteContent = res.currentContent;
      this.showCasConflictDialog = true;
      this.store.showToastResource(
        $r('app.string.board_cas_conflict_body', res.currentRevision, baseRev),
        true
      );
      this.store.triggerHapticPreset('warning');
      return;
    }
    if (res.ok) {
      this.editing = false;
      this.editingTargetKey = '';
      this.editBaseRevision = 0;
      this.casConflictRevision = 0;
      this.casConflictRemoteContent = '';
      this.showCasConflictDialog = false;
      this.store.sidePanelBoardDirty = false;
      this.store.showToastResource($r('app.string.board_saved_toast'), false);
      this.store.triggerHapticPreset('success');
      this.reloadBoard(false);
      return;
    }
    if (res.errorCode === 'cas_unsupported') {
      this.store.showToastResource($r('app.string.board_cas_unsupported_toast'), true);
    } else if (res.errorCode === 'snapshot_not_loaded') {
      this.store.showToastResource($r('app.string.board_snapshot_not_loaded'), true);
    } else if (res.errorCode === 'unbound') {
      this.store.showToastResource($r('app.string.board_workspace_unbound'), true);
    } else if (res.errorCode === 'loading') {
      this.store.showToastResource($r('app.string.board_workspace_loading'), true);
    } else if (res.errorCode === 'changed') {
      this.store.showToastResource($r('app.string.board_workspace_changed'), true);
    } else {
      this.store.showToastResource(
        res.errorMessage.length > 0
          ? $r('app.string.board_save_failed_detail', res.errorMessage)
          : $r('app.string.board_save_failed'),
        true,
        res.errorMessage
      );
    }
    this.store.triggerHapticPreset('warning');
  }

  private resolveCasReloadAndMerge(): void {
    const merged = mergeBoardCasDraft(this.casConflictRemoteContent, this.boardDraft);
    this.boardDraft = merged;
    this.editBaseRevision = this.casConflictRevision;
    if (this.editingTargetKey.length > 0) {
      this.store.setWorkspaceBoardDraft(this.editingTargetKey, merged, this.casConflictRevision);
    }
    this.showCasConflictDialog = false;
    this.store.triggerHapticPreset('selection');
  }

  private resolvePeerTitle(peer: AgentCardDto): string {
    const cleanTitle = peer.title.trim();
    if (cleanTitle.length > 0) {
      return cleanTitle;
    }
    const cleanHandle = (peer.handle ?? '').trim().replace(/^@+/, '');
    if (cleanHandle.length > 0) {
      return `@${cleanHandle}`;
    }
    return peer.provider_label;
  }

  private resolvePeerAliasesMeta(peer: AgentCardDto): string {
    const aliases = parsePeerHandleAliases(peer);
    if (aliases.length === 0) {
      return '';
    }
    const tagged: string[] = [];
    for (let i = 0; i < aliases.length; i++) {
      tagged.push(`@${aliases[i]}`);
    }
    const template = this.store.resolveResourceText($r('app.string.board_peer_aliases'), 'aka %s');
    return template.replace('%s', tagged.join(', '));
  }

  private submitSpawnPeer(): void {
    if (!this.hasVerifiedWorkspace || this.boardData === null) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    const ok = this.store.spawnScopedWorkspacePeer(
      this.tab.hostId,
      this.boardData.workspaceId,
      this.tab.cwd ?? '',
      this.peerHandleDraft,
      this.peerPromptDraft
    );
    if (ok) {
      this.peerHandleDraft = '';
      this.peerPromptDraft = '';
      this.reloadBoard(true);
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      // Row 1: Sub-tab switcher (horizontally scrollable safety net at 1.45x) + pinned Refresh circle
      Row({ space: OrbitTokens.SPACE_XS }) {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            Button('BOARD.md', { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(
                  this.subTab === 'board' ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgSecondary,
                  this.subTab === 'board' ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.subtleSurface
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
              .accessibilitySelected(this.subTab === 'board')
              .onClick((): void => {
                if (this.subTab !== 'board') {
                  this.subTab = 'board';
                  this.store.triggerHapticPreset('selection');
                }
              })

            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Text($r('app.string.board_peers_tab_count', this.boardData?.peers.length ?? 0))
                .attributeModifier(
                  orbitTextMeta(
                    this.subTab === 'peers' ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgSecondary,
                    FontWeight.Medium
                  )
                )
                .fontFeature('"tnum" 1')
                .maxLines(1)
            }
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .backgroundColor(
              this.subTab === 'peers' ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.subtleSurface
            )
            .accessibilitySelected(this.subTab === 'peers')
            .onClick((): void => {
              if (this.subTab !== 'peers') {
                this.subTab = 'peers';
                this.store.triggerHapticPreset('selection');
              }
            })
          }
          .alignItems(VerticalAlign.Center)
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      // Row 2: Single restrained status strip + non-clipping action cluster (reachable at 360vp up to 1.45x)
      if (this.hasVerifiedWorkspace && this.boardData !== null && (this.subTab === 'board' || !this.editing)) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          if (this.subTab === 'board' && this.canEditBoard && this.editing) {
            Row({ space: 6 }) {
              Text($r('app.string.board_revision_badge', this.editBaseRevision))
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ minWidth: 0 })
                .flexShrink(1)
              if (this.boardDraft !== this.boardData.content) {
                Row()
                  .width(OrbitTokens.DOT_SIZE)
                  .height(OrbitTokens.DOT_SIZE)
                  .borderRadius(OrbitTokens.DOT_SIZE / 2)
                  .backgroundColor(ORBIT_COLOR.statusWarning)
                  .flexShrink(0)
              }
            }
            .layoutWeight(1)
            .constraintSize({ minWidth: 0 })
            .justifyContent(FlexAlign.Start)
            .alignItems(VerticalAlign.Center)
            .clip(true)

            Row({ space: OrbitTokens.SPACE_XS }) {
              Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .onClick((): void => {
                  dismissHarmonyKeyboard(this.getUIContext());
                  if (this.editingTargetKey.length > 0) {
                    this.store.clearWorkspaceBoardDraft(this.editingTargetKey);
                  }
                  this.editing = false;
                  this.editingTargetKey = '';
                  this.showCasConflictDialog = false;
                  this.store.sidePanelBoardDirty = false;
                  this.store.triggerHapticPreset('selection');
                })

              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Row({ space: 6 }) {
                  if (this.savingBoard) {
                    OrbitSpinner({
                      spinnerSize: 13,
                      tone: 'onAccent'
                    })
                  }
                  Text($r('app.string.action_save'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.onAccent, FontWeight.Medium))
                    .maxLines(1)
                }
                .alignItems(VerticalAlign.Center)
              }
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
              .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
              .opacity(this.savingBoard ? 0.85 : (this.boardCasSupported ? 1 : 0.4))
              .enabled(!this.savingBoard && this.boardCasSupported)
              .onClick((): void => {
                void this.saveBoard(false);
              })
            }
            .flexShrink(0)
            .alignItems(VerticalAlign.Center)
          } else {
            Text(
              this.boardData.revision > 0
                ? $r(
                  'app.string.board_revision_header',
                  this.boardData.revision,
                  this.boardData.updatedBy.length > 0 ? ` · ${this.boardData.updatedBy}` : ''
                )
                : (this.boardData.workspace?.title ?? $r('app.string.board_shared_default_title'))
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            Row({ space: OrbitTokens.SPACE_XS }) {
              if (!this.editing) {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Text($r('app.string.board_dev_scripts'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: 112 })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .onClick((): void => {
                  if (this.boardData !== null) {
                    this.store.openWorkspaceScriptsSheet(
                      this.tab.hostId,
                      this.boardData.workspaceId,
                      this.boardData.workspace?.title ?? ''
                    );
                  }
                })
              }

              if (this.subTab === 'board' && this.canEditBoard) {
                if (this.boardData.content.length > 0) {
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    SymbolGlyph(
                      this.boardCopiedFeedback
                        ? $r('sys.symbol.checkmark')
                        : $r('sys.symbol.doc_text_on_doc_text')
                    )
                      .fontSize(16)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([
                        this.boardCopiedFeedback
                          ? ORBIT_COLOR.statusDirect
                          : ORBIT_COLOR.iconPrimary
                      ])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .symbolEffect(
                        new ReplaceSymbolEffect(EffectScope.WHOLE),
                        this.store.shellStore.reducedMotion ? 0 : this.boardCopiedSymbolTrigger
                      )
                  }
                  .width(OrbitTokens.HIT_COMPACT)
                  .height(OrbitTokens.HIT_COMPACT)
                  .padding(0)
                  .backgroundColor(
                    this.boardCopiedFeedback ? ORBIT_COLOR.statusDirectSoft : ORBIT_COLOR.subtleSurface
                  )
                  .accessibilityText($r('app.string.action_copy'))
                  .onClick((): void => {
                    this.copyBoardContent();
                  })
                }

                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  SymbolGlyph($r('sys.symbol.pencil_line'))
                    .fontSize(16)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([ORBIT_COLOR.iconPrimary])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                }
                .width(OrbitTokens.HIT_COMPACT)
                .height(OrbitTokens.HIT_COMPACT)
                .padding(0)
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .accessibilityText($r('app.string.action_edit'))
                .onClick((): void => {
                  this.beginEditing();
                })
              }
            }
            .flexShrink(0)
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .alignItems(VerticalAlign.Center)
      }

      if (!this.hasVerifiedWorkspace) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          if (this.isHostDetailLoading) {
            OrbitSpinner({
              spinnerSize: 18,
              tone: 'secondary'
            })
            Text($r('app.string.board_loading_metadata'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            Text($r('app.string.board_loading_metadata_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .textAlign(TextAlign.Center)
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          } else {
            SymbolGlyph($r('sys.symbol.doc_plaintext'))
              .fontSize(26)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.fgMuted])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            Text($r('app.string.board_unbound_title'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            Text($r('app.string.board_unbound_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .textAlign(TextAlign.Center)
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          }
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else if (this.subTab === 'board') {
        if (this.isSnapshotLoading) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Blank()
            OrbitSpinner({
              spinnerSize: 18,
              tone: 'secondary'
            })
            Text($r('app.string.board_loading_snapshot'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            Text($r('app.string.board_loading_snapshot_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .textAlign(TextAlign.Center)
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            Blank()
          }
          .width('100%')
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Center)
        } else if (this.editing) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            if (!this.boardCasSupported) {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Text($r('app.string.board_cas_unsupported_banner'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning, FontWeight.Medium))
                  .width('100%')
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Button($r('app.string.board_cas_force_overwrite'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.statusDanger))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .enabled(!this.savingBoard)
                    .onClick((): void => {
                      void this.saveBoard(true);
                    })
                }
                .width('100%')
              }
              .padding(OrbitTokens.SPACE_SM)
              .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .backgroundColor(ORBIT_COLOR.statusWarningSoft)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
            }

            if (this.showCasConflictDialog) {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Text($r('app.string.board_cas_conflict_title'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.statusDanger, FontWeight.Bold))
                  .width('100%')
                Text(
                  $r(
                    'app.string.board_cas_conflict_body',
                    this.casConflictRevision,
                    this.editBaseRevision
                  )
                )
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                  .fontFeature('"tnum" 1')
                  .width('100%')
                Flex({
                  wrap: FlexWrap.Wrap,
                  alignItems: ItemAlign.Center,
                  space: {
                    main: LengthMetrics.vp(OrbitTokens.SPACE_XS),
                    cross: LengthMetrics.vp(OrbitTokens.SPACE_XS)
                  }
                }) {
                  Button($r('app.string.board_cas_reload_merge'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.listCard))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .onClick((): void => {
                      this.resolveCasReloadAndMerge();
                    })
                  Button($r('app.string.board_cas_force_overwrite'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.statusDanger))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .enabled(!this.savingBoard)
                    .onClick((): void => {
                      void this.saveBoard(true);
                    })
                }
                .width('100%')
              }
              .padding(OrbitTokens.SPACE_SM)
              .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .backgroundColor(ORBIT_COLOR.statusDangerSoft)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
            }

            TextArea({ placeholder: $r('app.string.board_editor_placeholder'), text: this.boardDraft })
              .fontSize(OrbitTokens.FONT_META)
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .fontColor(ORBIT_COLOR.fgPrimary)
              .placeholderColor(ORBIT_COLOR.fgMuted)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              .padding(OrbitTokens.SPACE_MD)
              .margin({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                bottom: this.store.keyboardHeightVp > 0
                  ? OrbitTokens.SPACE_MD
                  : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
              })
              .layoutWeight(1)
              .enabled(!this.savingBoard)
              .onFocus((): void => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur((): void => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((val: string): void => {
                this.boardDraft = val;
                this.store.sidePanelBoardDirty = this.boardData !== null && val !== this.boardData.content;
                if (this.editingTargetKey.length > 0) {
                  this.store.setWorkspaceBoardDraft(this.editingTargetKey, val, this.editBaseRevision);
                }
              })
          }
          .width('100%')
          .layoutWeight(1)
        } else {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              if (this.boardData !== null && this.hasBoardContent) {
                RichMarkdownView({
                  blocks: this.parsedBoardBlocks,
                  fallbackText: this.boardData.content,
                  turnIndex: -1,
                  hostId: this.tab.hostId,
                  cwd: this.boardData.workspace?.cwd ?? (this.tab.cwd ?? ''),
                  inSheet: this.isRunningInCompactSheet
                })
              } else {
                Text($r('app.string.board_empty_notice'))
                  .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
                  .width('100%')
              }
            }
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_MD
                : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
            })
            .alignItems(HorizontalAlign.Start)
          }
          .align(Alignment.TopStart)
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        }
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          if (this.conflictRows.length > 0 && this.boardData !== null) {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text($r('app.string.board_conflictsTitle', this.conflictRows.length))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.statusWarning, FontWeight.Bold))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minWidth: 0 })
                    .layoutWeight(1)
                  Button(
                    this.conflictRows.length > 1
                      ? $r('app.string.board_resolveAllConflicts')
                      : $r('app.string.board_resolveConflictAction'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.statusWarning, ORBIT_COLOR.statusWarningSoft))
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minHeight: 28 })
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                    .flexShrink(0)
                    .onClick((): void => {
                      if (this.boardData !== null) {
                        this.store.resolveWorkspaceConflict(this.boardData.workspaceId, null, null, this.tab.hostId);
                        this.reloadBoard(true);
                      }
                    })
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)

                ForEach(
                  this.conflictRows,
                  (cf: OrbitScopedBoardConflictProjection): void => {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Column({ space: 2 }) {
                        Text(cf.summary)
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        if (cf.fileLabel.length > 0) {
                          Text(cf.fileLabel)
                            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                        }
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)

                      Button({ type: ButtonType.Circle, stateEffect: true }) {
                        SymbolGlyph($r('sys.symbol.checkmark'))
                          .fontSize(13)
                          .fontColor([ORBIT_COLOR.statusWarning])
                      }
                      .width(28)
                      .height(28)
                      .responseRegion({ x: -6, y: -6, width: 40, height: 40 })
                      .backgroundColor(ORBIT_COLOR.statusWarningSoft)
                      .flexShrink(0)
                      .accessibilityText($r('app.string.board_resolveConflictAction'))
                      .onClick((): void => {
                        if (this.boardData !== null) {
                          this.store.resolveWorkspaceConflict(
                            this.boardData.workspaceId,
                            cf.rawFilePath,
                            null,
                            this.tab.hostId
                          );
                          this.reloadBoard(true);
                        }
                      })
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Top)
                  },
                  (cf: OrbitScopedBoardConflictProjection): string => cf.stableKey
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .backgroundColor(ORBIT_COLOR.statusWarningSoft)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          }

          if (this.peerRows.length === 0) {
            ListItem() {
              Text($r('app.string.peers_empty_notice'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .padding(OrbitTokens.SPACE_MD)
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_MD)
            }
          } else {
            ForEach(
              this.peerRows,
              (row: OrbitScopedPeerRowProjection): void => {
                ListItem() {
                  OrbitAgentListItem({
                    variant: 'card',
                    leadingMode: 'avatar',
                    title: row.title,
                    status: row.status,
                    avatarSeedKey: row.peer.agent_id,
                    provider: row.peer.provider,
                    modelLabel: row.modelLabel,
                    effortLabel: row.effortLabel,
                    agentLabel: row.agentLabel,
                    secondaryMeta: row.aliasesMeta,
                    onItemClick: (): void => {
                      this.store.openPeerPanelTab(
                        this.tab.hostId,
                        row.peer,
                        this.tab.parentHostId ?? this.tab.hostId
                      );
                    }
                  })
                }
              },
              (row: OrbitScopedPeerRowProjection): string => row.stableKey
            )
          }

          // Spawn Workspace Peer form (P1-8) — concentric RADIUS_LG outer card with RADIUS_SM inner inputs
          ListItem() {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Text($r('app.string.peers_spawn_title'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Bold))

              TextInput({ placeholder: $r('app.string.peers_handle_placeholder'), text: this.peerHandleDraft })
                .attributeModifier(this.peerHandleInputMod)
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .width('100%')
                .onFocus((): void => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur((): void => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string): void => {
                  this.peerHandleDraft = val;
                })

              TextArea({ placeholder: $r('app.string.peers_prompt_placeholder'), text: this.peerPromptDraft })
                .fontSize(OrbitTokens.FONT_META)
                .fontColor(ORBIT_COLOR.fgPrimary)
                .placeholderColor(ORBIT_COLOR.fgMuted)
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                .backgroundColor(ORBIT_COLOR.recessed)
                .borderRadius(OrbitTokens.RADIUS_SM)
                .constraintSize({ minHeight: 56, maxHeight: 110 })
                .width('100%')
                .onFocus((): void => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur((): void => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string): void => {
                  this.peerPromptDraft = val;
                })

              Button($r('app.string.board_spawn_peer_action'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .enabled(this.peerPromptDraft.trim().length > 0)
                .onClick((): void => {
                  this.submitSpawnPeer();
                })
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
            .alignItems(HorizontalAlign.Start)
          }

          // Recent Workspace Events (P1-8)
          if (this.eventRows.length > 0) {
            ListItem() {
              OrbitSectionHeader({
                title: $r('app.string.board_recent_activity'),
                isFirst: true
              })
            }

            ForEach(
              this.eventRows,
              (ev: OrbitScopedBoardEventProjection): void => {
                ListItem() {
                  Column({ space: OrbitTokens.SPACE_MICRO }) {
                    Text(ev.summary)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(ev.metaLine)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_SM)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .alignItems(HorizontalAlign.Start)
                  .accessibilityGroup(true)
                }
              },
              (ev: OrbitScopedBoardEventProjection): string => ev.stableKey
            )
          }
        }
        .width('100%')
        .layoutWeight(1)
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          bottom: 0
        })
        .contentEndOffset(
          this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        )
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
