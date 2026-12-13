import { common } from '@kit.AbilityKit';
import { LengthMetrics, UIContext } from '@kit.ArkUI';
import {
  DiffFileDto,
  DiffLineDto,
  FlatDiffRowDto,
  GitCreatePrResultDto,
  GitReviewDto,
  GitStashEntryDto,
  HighlightedCodeDto,
  HighlightedTokenDto,
  WorkspaceFileViewDto,
  basenameOfPath,
  isAutoCollapsedDiffPath,
  matchesGitDiscardConfirmation,
  mergeWorkspaceFileChunk,
  nonBlankPath,
  resolveGitDiffRowActionPath
} from '../../model/OrbitTypes';
import {
  OrbitGitDiffModeState,
  OrbitHarmonyStore,
  OrbitScopedGitCollabData
} from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { openExternalLinkSmart } from '../../model/OrbitDeviceBridge';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  ORBIT_CODE_HIGHLIGHT_PAGE_LINES,
  OrbitCodeLineItem,
  OrbitVirtualCodeDataSource,
  measureCodeLineDisplayColumns
} from './OrbitVirtualCodeDataSource';
import {
  OrbitSidePanelTab,
  canonicalFileTabId,
  encodeSidePanelKeyTuple,
  isSameFileTarget
} from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitSearchIcons,
  orbitSpanMetaFont,
  orbitSpanMonoFont,
  orbitSurface,
  orbitSwitchPointColor,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitSymbolSource } from '../../theme/OrbitSymbolFont';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitDisclosureChevron,
  OrbitIcon,
  OrbitInsetScrollBar,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import {
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll,
  sampleOrbitHorizontalScroller
} from '../shell/DrawerGestureLogic';
import { OrbitPullRefreshController } from '../settings/OrbitSettingsNavModel';
import { RichMarkdownView } from '../stage/RichMarkdownView';
import { isDirectImagePreviewPath } from '../stage/StageLinkLogic';

const INITIAL_DIFF_LINE_CAP: number = 120;
const MAX_DIFF_CONTENT_WIDTH_VP: number = 4400;
const MAX_CODE_CONTENT_WIDTH_VP: number = 4800;

function resolveActiveMonoFontScale(uiContext: UIContext): number {
  try {
    const rawCtx = uiContext.getHostContext();
    if (rawCtx !== undefined) {
      const uiAbilityCtx = rawCtx as common.UIAbilityContext;
      const rawScale = uiAbilityCtx.config?.fontSizeScale;
      if (rawScale !== undefined && Number.isFinite(rawScale) && rawScale > 0) {
        return Math.max(0.85, Math.min(OrbitTokens.MAX_FONT_SCALE_BODY, rawScale));
      }
    }
  } catch (_err) {
    // Fall back to default unscaled monospace metrics when host context is unavailable.
  }
  return 1.0;
}

function resolvePrStateFgColor(
  state: string | null | undefined,
  isDraft: boolean | undefined
): ResourceColor {
  const upper = (state ?? 'OPEN').trim().toUpperCase();
  if (upper === 'MERGED') {
    return ORBIT_COLOR.statusRelay;
  }
  if (upper === 'CLOSED') {
    return ORBIT_COLOR.statusDanger;
  }
  if (upper === 'DRAFT' || isDraft === true) {
    return ORBIT_COLOR.fgSecondary;
  }
  return ORBIT_COLOR.statusDirect;
}

function resolvePrStateBgColor(
  state: string | null | undefined,
  isDraft: boolean | undefined
): ResourceColor {
  const upper = (state ?? 'OPEN').trim().toUpperCase();
  if (upper === 'MERGED') {
    return ORBIT_COLOR.statusRelaySoft;
  }
  if (upper === 'CLOSED') {
    return ORBIT_COLOR.statusDangerSoft;
  }
  if (upper === 'DRAFT' || isDraft === true) {
    return ORBIT_COLOR.subtleSurface;
  }
  return ORBIT_COLOR.statusDirectSoft;
}

interface OrbitFileTarget {
  hostId: string;
  cwd: string;
  path: string;
}

function fileTargetRenderSig(target: OrbitFileTarget | null): string {
  if (target === null) {
    return '';
  }
  return encodeSidePanelKeyTuple(['file_target', target.hostId, target.cwd, target.path]);
}

function emptyGitCollab(): OrbitScopedGitCollabData {
  return {
    prStatus: null,
    stashes: [],
    conflicts: [],
    rebaseStatus: null
  };
}

/**
 * Scoped Git Review & Collaboration tab (`kind === 'review'`).
 * Strictly reads `tab.hostId`, `tab.cwd`, and `tab.path` — NEVER falls back to global host/cwd.
 * Restores full baseline Git actions: stage/unstage (file & all), commit + amend + AI message,
 * stash save/pop, PR status/create/copy, conflict & rebase continue/abort, and tap-to-quote lines.
 */
@ComponentV2
export struct OrbitScopedGitTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private stagedMode: boolean = false;
  @Local private reviewData: GitReviewDto | null = null;
  @Local private collabData: OrbitScopedGitCollabData = emptyGitCollab();
  @Local private manuallyExpandedPaths: string[] = [];
  @Local private manuallyCollapsedPaths: string[] = [];
  @Local private uncappedPaths: string[] = [];
  @Local private filterQuery: string = '';
  @Local private writeBusy: boolean = false;
  @Local private showCommitPanel: boolean = false;
  @Local private commitMessageInput: string = '';
  @Local private commitAmend: boolean = false;
  @Local private showPrPanel: boolean = false;
  @Local private prTitleInput: string = '';
  @Local private prBodyInput: string = '';
  @Local private prDraft: boolean = false;
  @Local private showPushPanel: boolean = false;
  @Local private pushRemoteInput: string = '';
  @Local private pushBranchInput: string = '';
  @Local private pushSetUpstream: boolean = false;
  @Local private showStashListPanel: boolean = false;
  @Local private discardTargetPath: string = '';
  @Local private discardConfirmInput: string = '';
  @Local private discardIncludeUntracked: boolean = false;
  @Local private diffModeState: OrbitGitDiffModeState = 'idle';
  @Local private diffViewportWidthVp: number = 340;
  @Local private diffScrollXOffsetVp: number = 0;

  private lastTargetKey: string = '';
  private lastBoundHostId: string = '';
  private lastBoundCwd: string | null = null;
  private lastBoundPath: string | null = null;
  private targetVersion: number = 0;
  @Local private isRefreshing: boolean = false;
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  private readonly diffVScroller: Scroller = new Scroller();
  private readonly diffHScroller: Scroller = new Scroller();
  private readonly gitActionScroller: Scroller = new Scroller();
  private collabSeq: number = 0;
  private writeSeq: number = 0;
  private commitDraftVersion: number = 0;
  private prDraftVersion: number = 0;
  private disposed: boolean = false;
  @Local private store: OrbitHarmonyStore = orbitRuntime();

  private get ignoreDrawerArbiter(): boolean {
    if (this.compactSheetMode) {
      return true;
    }
    const shell = this.store.shellStore;
    return shell.breakpoint === 'sm' || !shell.resolveLayout(this.store.sidePanelStore.isOpen).sidePanelInline;
  }

  private effectiveScopeKey(): string {
    const clean = this.scopeKey.trim();
    return clean.length > 0 ? clean : this.store.sidePanelStore.activeScopeKey;
  }

  private currentTargetKey(): string {
    const cwd = this.tab.cwd !== null ? this.tab.cwd : '';
    const path = this.tab.path !== null ? this.tab.path : '';
    return encodeSidePanelKeyTuple(['git_review', this.scopeKey, this.tab.tabId, this.tab.hostId, cwd, path]);
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.stagedMode = this.tab.gitStaged === true;
    this.lastTargetKey = this.currentTargetKey();
    this.lastBoundHostId = this.tab.hostId;
    this.lastBoundCwd = this.tab.cwd;
    this.lastBoundPath = this.tab.path;
    this.commitMessageInput = this.store.getGitCommitDraft(this.lastTargetKey);
    this.reloadScopedGit(true);
    void this.refreshCollabStatus();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.pullRefreshCtrl.unmount();
    this.isRefreshing = false;
    this.targetVersion += 1;
    this.collabSeq += 1;
    this.writeSeq += 1;
    this.commitDraftVersion += 1;
    this.prDraftVersion += 1;
    const hostToRelease = this.lastBoundHostId.length > 0 ? this.lastBoundHostId : this.tab.hostId;
    const cwdToRelease = this.lastBoundHostId.length > 0 ? this.lastBoundCwd : this.tab.cwd;
    const pathToRelease = this.lastBoundHostId.length > 0 ? this.lastBoundPath : this.tab.path;
    this.store.releaseGitDiffTrackerIfUnused(hostToRelease, cwdToRelease, pathToRelease);
  }

  @Monitor('tab', 'scopeKey', 'store.gitPanelRevision', 'store.panelDataRevision')
  onTabOrDataChanged(_mon: IMonitor): void {
    const nextKey = this.currentTargetKey();
    if (nextKey !== this.lastTargetKey) {
      const prevHost = this.lastBoundHostId;
      const prevCwd = this.lastBoundCwd;
      const prevPath = this.lastBoundPath;
      this.lastTargetKey = nextKey;
      this.lastBoundHostId = this.tab.hostId;
      this.lastBoundCwd = this.tab.cwd;
      this.lastBoundPath = this.tab.path;
      // Same-kind Review tab takeover (A closed -> B rebinds this component): release A's heavy
      // diff body cache immediately (R5-P1-1).
      if (prevHost.length > 0) {
        this.store.releaseGitDiffTrackerIfUnused(prevHost, prevCwd, prevPath);
      }
      this.targetVersion += 1;
      if (this.pullRefreshCtrl.onScopeChanged(nextKey)) {
        this.isRefreshing = false;
      }
      this.collabSeq += 1;
      this.writeSeq += 1;
      this.commitDraftVersion += 1;
      this.prDraftVersion += 1;
      this.stagedMode = this.tab.gitStaged === true;
      this.reviewData = null;
      this.diffModeState = 'idle';
      this.collabData = emptyGitCollab();
      this.manuallyExpandedPaths = [];
      this.manuallyCollapsedPaths = [];
      this.uncappedPaths = [];
      this.filterQuery = '';
      this.writeBusy = false;
      this.showCommitPanel = false;
      this.commitMessageInput = this.store.getGitCommitDraft(nextKey);
      this.commitAmend = false;
      this.showPrPanel = false;
      this.prTitleInput = '';
      this.prBodyInput = '';
      this.prDraft = false;
      this.showPushPanel = false;
      this.pushRemoteInput = '';
      this.pushBranchInput = '';
      this.pushSetUpstream = false;
      this.showStashListPanel = false;
      this.discardTargetPath = '';
      this.discardConfirmInput = '';
      this.discardIncludeUntracked = false;
      this.resetDiffHorizontalScroll();
      this.reloadScopedGit(true, true);
      void this.refreshCollabStatus();
      return;
    }
    const desiredStaged = this.tab.gitStaged === true;
    if (this.tab.gitStaged !== undefined && desiredStaged !== this.stagedMode) {
      this.stagedMode = desiredStaged;
      this.resetDiffHorizontalScroll();
      this.reloadScopedGit(true, false);
      return;
    }
    this.reloadScopedGit(false, false);
  }

  private reloadScopedGit(
    triggerRemote: boolean,
    includeStatus: boolean = true,
    reuseInFlight: boolean = false
  ): void {
    const host = this.tab.hostId.trim();
    const cwd = nonBlankPath(this.tab.cwd);
    if (host.length === 0 || cwd.length === 0) {
      this.reviewData = null;
      this.diffModeState = 'idle';
      return;
    }
    this.reviewData = this.store.loadScopedGitReview(
      host,
      cwd,
      this.stagedMode,
      this.tab.path,
      triggerRemote,
      includeStatus,
      reuseInFlight
    );
    this.diffModeState = this.store.getScopedGitDiffModeState(
      host,
      cwd,
      this.stagedMode,
      this.tab.path
    );
  }

  private async refreshCollabStatus(): Promise<void> {
    const host = this.tab.hostId.trim();
    const cwd = nonBlankPath(this.tab.cwd);
    const targetKey = this.currentTargetKey();
    const tv = this.targetVersion;
    this.collabSeq += 1;
    const cSeq = this.collabSeq;
    if (host.length === 0 || cwd.length === 0) {
      this.collabData = emptyGitCollab();
      return;
    }
    const loaded = await this.store.loadScopedGitCollabStatus(host, cwd);
    if (!this.disposed && tv === this.targetVersion && cSeq === this.collabSeq && targetKey === this.currentTargetKey()) {
      this.collabData = loaded;
    }
  }

  private handlePullRefresh(): void {
    const targetKey = this.currentTargetKey();
    this.store.triggerHaptic('selection');
    void this.pullRefreshCtrl.run(
      targetKey,
      async (): Promise<void> => {
        this.reloadScopedGit(true, true, false);
        await this.refreshCollabStatus();
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private async runScopedWrite(fn: (host: string, cwd: string) => Promise<boolean>): Promise<boolean> {
    const host = this.tab.hostId.trim();
    const cwd = nonBlankPath(this.tab.cwd);
    const targetKey = this.currentTargetKey();
    if (host.length === 0 || cwd.length === 0 || this.writeBusy) {
      return false;
    }
    const tv = this.targetVersion;
    this.writeSeq += 1;
    const wSeq = this.writeSeq;
    this.writeBusy = true;
    const ok = await fn(host, cwd);
    // Use targetVersion + writeSeq (isolated from collabSeq) so concurrent manual refresh never strands writeBusy (P1-8).
    if (this.disposed || tv !== this.targetVersion || wSeq !== this.writeSeq || targetKey !== this.currentTargetKey()) {
      return false;
    }
    this.writeBusy = false;
    if (ok) {
      // R19-N2: Reuse the single post-mutation in-flight request already dispatched by native core
      // (while manual refresh buttons continue to call `reloadScopedGit(true)` with reuse=false).
      this.reloadScopedGit(true, false, true);
      void this.refreshCollabStatus();
    }
    return ok;
  }

  @Computed
  get diffFiles(): DiffFileDto[] {
    if (this.diffModeState !== 'confirmed') {
      return [];
    }
    const all = this.reviewData !== null ? this.reviewData.diff_files : [];
    const q = this.filterQuery.trim().toLowerCase();
    if (q.length === 0) {
      return all;
    }
    const out: DiffFileDto[] = [];
    for (let i = 0; i < all.length; i++) {
      if (
        all[i].path.toLowerCase().indexOf(q) >= 0 ||
        basenameOfPath(all[i].path).toLowerCase().indexOf(q) >= 0
      ) {
        out.push(all[i]);
      }
    }
    return out;
  }

  @Computed
  get allCodeCollapsed(): boolean {
    const files = this.diffFiles;
    if (files.length === 0) {
      return false;
    }
    let hasCodeFile = false;
    for (let i = 0; i < files.length; i++) {
      const p = files[i].path;
      if (!isAutoCollapsedDiffPath(p)) {
        hasCodeFile = true;
        if (!this.isFileCollapsed(p)) {
          return false;
        }
      }
    }
    if (!hasCodeFile) {
      for (let i = 0; i < files.length; i++) {
        if (!this.isFileCollapsed(files[i].path)) {
          return false;
        }
      }
    }
    return true;
  }

  @Computed
  get flatDiffRows(): FlatDiffRowDto[] {
    const files = this.diffFiles;
    const rows: FlatDiffRowDto[] = [];
    for (let fIdx = 0; fIdx < files.length; fIdx++) {
      const df: DiffFileDto = files[fIdx];
      const autoGen = isAutoCollapsedDiffPath(df.path);
      const collapsed = this.isFileCollapsed(df.path);
      rows.push({
        key: `hdr_${df.path}_${df.additions}_${df.deletions}`,
        rowKind: 'file_header',
        filePath: df.path,
        additions: df.additions,
        deletions: df.deletions,
        isCollapsed: collapsed,
        isAutoGenerated: autoGen,
        totalLineCount: df.lines.length,
        hiddenLineCount: 0,
        line: null
      });
      if (!collapsed) {
        const isUncapped = this.uncappedPaths.indexOf(df.path) >= 0;
        const limit = isUncapped ? df.lines.length : Math.min(INITIAL_DIFF_LINE_CAP, df.lines.length);
        for (let lIdx = 0; lIdx < limit; lIdx++) {
          rows.push({
            key: `ln_${df.path}_${lIdx}_${df.lines[lIdx].kind}`,
            rowKind: 'diff_line',
            filePath: df.path,
            additions: 0,
            deletions: 0,
            isCollapsed: false,
            isAutoGenerated: autoGen,
            totalLineCount: df.lines.length,
            hiddenLineCount: 0,
            line: df.lines[lIdx]
          });
        }
        if (!isUncapped && df.lines.length > INITIAL_DIFF_LINE_CAP) {
          rows.push({
            key: `more_${df.path}_${df.lines.length}`,
            rowKind: 'show_more',
            filePath: df.path,
            additions: 0,
            deletions: 0,
            isCollapsed: false,
            isAutoGenerated: autoGen,
            totalLineCount: df.lines.length,
            hiddenLineCount: df.lines.length - INITIAL_DIFF_LINE_CAP,
            line: null
          });
        }
      }
    }
    return rows;
  }

  @Computed
  get totalWorkingTreeChangeCount(): number {
    const statusCount = this.reviewData?.status?.files.length ?? 0;
    return Math.max(this.diffFiles.length, statusCount);
  }

  @Computed
  get isInlineSidePanelMode(): boolean {
    return (
      this.store.shellStore.breakpoint !== 'sm' &&
      this.store.shellStore.resolveLayout(this.store.sidePanelStore.isOpen).sidePanelInline
    );
  }

  @Computed
  get branchText(): string {
    const st = this.reviewData?.status ?? null;
    if (st !== null && st.branch !== null && st.branch.length > 0) {
      let suffix = '';
      if (st.ahead > 0) {
        suffix += ` ↑${st.ahead}`;
      }
      if (st.behind > 0) {
        suffix += ` ↓${st.behind}`;
      }
      return `${st.branch}${suffix}`;
    }
    const cwd = this.tab.cwd !== null ? this.tab.cwd : '';
    return cwd.length > 0 ? basenameOfPath(cwd) : '';
  }

  private requestStashWithConfirm(): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.git_stash_confirm_title'),
      message: $r('app.string.git_stash_confirm_body'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        action: () => {}
      },
      secondaryButton: {
        value: $r('app.string.git_stash_save'),
        fontColor: ORBIT_COLOR.accentPrimary,
        action: () => {
          void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
            this.store.gitSaveScopedStash(h, c, null, true)
          );
        }
      }
    });
  }

  private isFileCollapsed(filePath: string): boolean {
    if (isAutoCollapsedDiffPath(filePath)) {
      return this.manuallyExpandedPaths.indexOf(filePath) < 0;
    }
    return this.manuallyCollapsedPaths.indexOf(filePath) >= 0;
  }

  private toggleFileCollapsed(filePath: string): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, () => {
      if (isAutoCollapsedDiffPath(filePath)) {
        const idx = this.manuallyExpandedPaths.indexOf(filePath);
        this.manuallyExpandedPaths = idx < 0
          ? this.manuallyExpandedPaths.concat([filePath])
          : this.manuallyExpandedPaths.filter((p: string) => p !== filePath);
      } else {
        const idx = this.manuallyCollapsedPaths.indexOf(filePath);
        this.manuallyCollapsedPaths = idx < 0
          ? this.manuallyCollapsedPaths.concat([filePath])
          : this.manuallyCollapsedPaths.filter((p: string) => p !== filePath);
      }
    });
    this.store.triggerHapticPreset('selection');
  }

  private toggleCollapseExpandAll(): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, () => {
      if (this.allCodeCollapsed) {
        this.manuallyCollapsedPaths = [];
      } else {
        const collapsed: string[] = [];
        for (let i = 0; i < this.diffFiles.length; i++) {
          if (!isAutoCollapsedDiffPath(this.diffFiles[i].path)) {
            collapsed.push(this.diffFiles[i].path);
          }
        }
        this.manuallyExpandedPaths = [];
        this.manuallyCollapsedPaths = collapsed;
      }
    });
    this.store.triggerHapticPreset('selection');
  }

  private expandAllLinesForFile(filePath: string): void {
    if (this.uncappedPaths.indexOf(filePath) >= 0) {
      return;
    }
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, () => {
      this.uncappedPaths = this.uncappedPaths.concat([filePath]);
    });
    this.store.triggerHapticPreset('selection');
  }

  private resolveRowActionPath(rowPath: string): string {
    return resolveGitDiffRowActionPath(
      rowPath,
      this.reviewData !== null ? this.reviewData.selected_path : null
    );
  }

  private isUntrackedPath(targetPath: string): boolean {
    const files = this.reviewData?.status?.files ?? [];
    for (let i = 0; i < files.length; i++) {
      if (files[i].path === targetPath) {
        return files[i].status.indexOf('?') >= 0;
      }
    }
    return false;
  }

  private openDiscardConfirmForFile(targetPath: string): void {
    this.discardTargetPath = targetPath;
    this.discardConfirmInput = '';
    this.discardIncludeUntracked = this.isUntrackedPath(targetPath);
    this.showCommitPanel = false;
    this.showPrPanel = false;
    this.showPushPanel = false;
    this.showStashListPanel = false;
  }

  private canConfirmDiscard(): boolean {
    return !this.writeBusy && matchesGitDiscardConfirmation(this.discardTargetPath, this.discardConfirmInput);
  }

  @Computed
  get fileGutterDigitsMap(): Map<string, number> {
    const map: Map<string, number> = new Map<string, number>();
    const files = this.diffFiles;
    for (let fIdx = 0; fIdx < files.length; fIdx++) {
      const df: DiffFileDto = files[fIdx];
      let maxLineNo = 0;
      for (let lIdx = 0; lIdx < df.lines.length; lIdx++) {
        const ln: DiffLineDto = df.lines[lIdx];
        if (ln.old_line !== null && ln.old_line > maxLineNo) {
          maxLineNo = ln.old_line;
        }
        if (ln.new_line !== null && ln.new_line > maxLineNo) {
          maxLineNo = ln.new_line;
        }
      }
      const digits = maxLineNo >= 100000 ? 6 : (maxLineNo >= 10000 ? 5 : (maxLineNo >= 1000 ? 4 : 3));
      map.set(df.path, digits);
    }
    return map;
  }

  @Computed
  get diffMaxVisualWidthCols(): number {
    const rows = this.flatDiffRows;
    let maxCols = 40;
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i];
      if (row.rowKind !== 'diff_line' || row.line === null) {
        continue;
      }
      const ln = row.line;
      const contentCols = measureCodeLineDisplayColumns(ln.content);
      const isHeader = ln.kind === 'hunk_header' || ln.kind === 'meta';
      const gutterCols = isHeader ? 0 : (this.gutterDigitsForFile(row.filePath) * 2 + 4);
      const totalCols = contentCols + gutterCols;
      if (totalCols > maxCols) {
        maxCols = totalCols;
      }
    }
    return maxCols;
  }

  private gutterDigitsForFile(filePath: string): number {
    return this.fileGutterDigitsMap.get(filePath) ?? 3;
  }

  private diffPinnedRowWidthVp(): number {
    return Math.max(200, this.diffViewportWidthVp - OrbitTokens.SPACE_MD * 2);
  }

  private computedDiffContentWidthVp(): number {
    const scale = resolveActiveMonoFontScale(this.getUIContext());
    const needed = Math.round(
      this.diffMaxVisualWidthCols * 8.0 * scale +
      OrbitTokens.SPACE_SM * 2 +
      OrbitTokens.SPACE_MD * 2 +
      24
    );
    return Math.max(this.diffViewportWidthVp, Math.min(MAX_DIFF_CONTENT_WIDTH_VP, needed));
  }

  private syncDiffHorizontalOffset(): void {
    const sample = sampleOrbitHorizontalScroller(this.diffHScroller);
    if (!sample.offsetKnown) {
      return;
    }
    const maxScrollX = Math.max(0, this.computedDiffContentWidthVp() - this.diffViewportWidthVp);
    const clampedX = Math.max(0, Math.min(maxScrollX, sample.xOffsetVp));
    if (Math.abs(clampedX - this.diffScrollXOffsetVp) >= 0.5) {
      this.diffScrollXOffsetVp = clampedX;
    }
  }

  private resetDiffHorizontalScroll(): void {
    this.diffScrollXOffsetVp = 0;
    try {
      this.diffHScroller.scrollTo({ xOffset: 0, yOffset: 0, animation: false });
    } catch (_err) {
      // Ignore if diff horizontal Scroll is not mounted.
    }
  }

  private formatLineGutter(ln: DiffLineDto, digits: number = 3): string {
    if (ln.kind === 'hunk_header' || ln.kind === 'meta') {
      return '';
    }
    const blank = ''.padStart(digits, ' ');
    const oldStr = ln.old_line !== null ? ln.old_line.toString().padStart(digits, ' ') : blank;
    const newStr = ln.new_line !== null ? ln.new_line.toString().padStart(digits, ' ') : blank;
    return `${oldStr} ${newStr}`;
  }

  @Builder
  private renderScopedDiffList() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Scroll(this.diffHScroller) {
        List({ space: 0, scroller: this.diffVScroller }) {
          Repeat<FlatDiffRowDto>(this.flatDiffRows)
            .key((r: FlatDiffRowDto): string => r.key)
            .templateId((r: FlatDiffRowDto): string => r.rowKind)
            .template('file_header', (ri: RepeatItem<FlatDiffRowDto>) => {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  // Sibling clickable header area (no nested Button inside Button; BUG-022)
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    OrbitDisclosureChevron({
                      expanded: !ri.item.isCollapsed,
                      iconSize: 12,
                      slotSize: 16,
                      iconColor: ORBIT_COLOR.fgMuted
                    })

                    Text(ri.item.filePath)
                      .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .ellipsisMode(EllipsisMode.CENTER)
                      .constraintSize({ minWidth: 0 })
                      .layoutWeight(1)

                    if (ri.item.additions > 0) {
                      Text(`+${ri.item.additions}`)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDirect, FontWeight.Bold))
                        .fontFeature('"tnum" 1')
                        .maxLines(1)
                        .flexShrink(0)
                    }
                    if (ri.item.deletions > 0) {
                      Text(`-${ri.item.deletions}`)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger, FontWeight.Bold))
                        .fontFeature('"tnum" 1')
                        .maxLines(1)
                        .flexShrink(0)
                    }
                  }
                  .layoutWeight(1)
                  .constraintSize({ minWidth: 0, minHeight: OrbitTokens.HIT_COMPACT })
                  .clip(true)
                  .alignItems(VerticalAlign.Center)
                  .accessibilityGroup(true)
                  .onClick(() => {
                    dismissHarmonyKeyboard(this.getUIContext());
                    this.toggleFileCollapsed(ri.item.filePath);
                  })

                  if (!this.stagedMode) {
                    Button($r('app.string.git_discard'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(ORBIT_COLOR.statusDanger, ORBIT_COLOR.statusDangerSoft)
                      )
                      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                      .flexShrink(0)
                      .enabled(!this.writeBusy)
                      .onClick(() => {
                        const targetPath = this.resolveRowActionPath(ri.item.filePath);
                        this.openDiscardConfirmForFile(targetPath);
                      })
                  }

                  Button(
                    this.stagedMode ? $r('app.string.git_unstage') : $r('app.string.git_stage'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.accentPrimarySoft)
                    )
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                    .flexShrink(0)
                    .enabled(!this.writeBusy)
                    .onClick(() => {
                      const targetPath = this.resolveRowActionPath(ri.item.filePath);
                      if (this.stagedMode) {
                        void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                          this.store.gitUnstageScopedPaths(h, c, [targetPath], false)
                        );
                      } else {
                        void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                          this.store.gitStageScopedPaths(h, c, [targetPath], false)
                        );
                      }
                    })
                }
                .width(this.diffPinnedRowWidthVp())
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 4, bottom: 4 })
                .margin({ top: OrbitTokens.SPACE_XS })
                .translate({ x: this.diffScrollXOffsetVp })
                .backgroundColor(ORBIT_COLOR.listCard)
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .align(Alignment.Start)
            })
            .template('show_more', (ri: RepeatItem<FlatDiffRowDto>) => {
              ListItem() {
                Button({ type: ButtonType.Normal, stateEffect: true }) {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Text($r('app.string.git_show_all_lines', ri.item.totalLineCount))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                      .fontFeature('"tnum" 1')
                    Text(`(+${ri.item.hiddenLineCount})`)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                      .fontFeature('"tnum" 1')
                  }
                }
                .width(this.diffPinnedRowWidthVp())
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .margin({ top: 2, bottom: OrbitTokens.SPACE_XS })
                .translate({ x: this.diffScrollXOffsetVp })
                .accessibilityGroup(true)
                .onClick(() => {
                  this.expandAllLinesForFile(ri.item.filePath);
                })
              }
              .width('100%')
              .align(Alignment.Start)
            })
            .template('diff_line', (ri: RepeatItem<FlatDiffRowDto>) => {
              ListItem() {
                if (ri.item.line !== null) {
                  if (ri.item.line.kind === 'hunk_header' || ri.item.line.kind === 'meta') {
                    Row() {
                      Text(ri.item.line.content)
                        .fontFamily(OrbitTokens.FAMILY_MONO)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(
                          ri.item.line.kind === 'hunk_header' ? FontWeight.Medium : FontWeight.Normal
                        )
                        .fontColor(
                          ri.item.line.kind === 'hunk_header'
                            ? ORBIT_COLOR.statusInfo
                            : ORBIT_COLOR.fgSecondary
                        )
                        .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.END)
                        .copyOption(CopyOptions.LocalDevice)
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 3, bottom: 3 })
                    .backgroundColor(ORBIT_COLOR.subtleSurface)
                    .alignItems(VerticalAlign.Center)
                    .accessibilityGroup(true)
                  } else {
                    Row({ space: 0 }) {
                      Text(this.formatLineGutter(ri.item.line, this.gutterDigitsForFile(ri.item.filePath)))
                        .fontFamily(OrbitTokens.FAMILY_MONO)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontColor(
                          (ri.item.line.kind === 'added' || ri.item.line.kind === 'removed')
                            ? ORBIT_COLOR.fgSecondary
                            : ORBIT_COLOR.fgMuted
                        )
                        .fontFeature('"tnum" 1')
                        .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                        .maxLines(1)
                        .flexShrink(0)
                        .padding({ right: 6 })
                      Text(
                        ri.item.line.kind === 'added'
                          ? '+'
                          : (ri.item.line.kind === 'removed' ? '-' : ' ')
                      )
                        .fontFamily(OrbitTokens.FAMILY_MONO)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(FontWeight.Bold)
                        .fontColor(
                          ri.item.line.kind === 'added'
                            ? ORBIT_COLOR.statusDirect
                            : (ri.item.line.kind === 'removed' ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.fgMuted)
                        )
                        .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                        .maxLines(1)
                        .flexShrink(0)
                        .padding({ right: 6 })
                      Text(ri.item.line.content)
                        .fontFamily(OrbitTokens.FAMILY_MONO)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontColor(
                          ri.item.line.kind === 'added'
                            ? ORBIT_COLOR.statusDirect
                            : (ri.item.line.kind === 'removed' ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.fgPrimary)
                        )
                        .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.END)
                        .copyOption(CopyOptions.LocalDevice)
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 2, bottom: 2 })
                    .backgroundColor(
                      ri.item.line.kind === 'added'
                        ? ORBIT_COLOR.diffAddedBg
                        : (ri.item.line.kind === 'removed' ? ORBIT_COLOR.diffRemovedBg : ORBIT_COLOR.code)
                    )
                    .alignItems(VerticalAlign.Center)
                    .accessibilityGroup(true)
                    .onClick(() => {
                      const ln = ri.item.line;
                      if (ln !== null && ln.kind !== 'meta' && ln.kind !== 'hunk_header') {
                        this.store.quoteDiffLineIntoComposer(this.resolveRowActionPath(ri.item.filePath), ln);
                      }
                    })
                  }
                }
              }
              .width('100%')
            })
            .each((_ri: RepeatItem<FlatDiffRowDto>) => {
              ListItem() {}
            })
            .virtualScroll({ totalCount: this.flatDiffRows.length })
        }
        .width(this.computedDiffContentWidthVp())
        .height('100%')
        .alignListItem(ListItemAlign.Start)
        .cachedCount(8)
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          bottom: this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (
              (this.store.shellStore.isTextInputFocused || this.store.keyboardHeightVp > 0) &&
              isUserInitiatedScrollSource(scrollSource) &&
              Math.abs(scrollOffset) > 1
            ) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
      }
      .align(Alignment.TopStart)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(12) })
      .width('100%')
      .height('100%')
      .onTouch((event: TouchEvent): void => {
        handleOrbitHorizontalScrollTouch(event, this.diffHScroller, this.ignoreDrawerArbiter);
      })
      .onWillScroll(
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
          return handleOrbitHorizontalWillScroll(
            xOffset,
            scrollState,
            scrollSource,
            this.diffHScroller,
            false,
            this.ignoreDrawerArbiter
          );
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        handleOrbitHorizontalDidScroll(xOffset, scrollState, this.ignoreDrawerArbiter);
        this.syncDiffHorizontalOffset();
      })
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        const w = Number(newArea.width);
        if (Number.isFinite(w) && w > 120 && Math.abs(w - this.diffViewportWidthVp) >= 2) {
          this.diffViewportWidthVp = w;
          this.syncDiffHorizontalOffset();
        }
      })

      OrbitInsetScrollBar({
        scroller: this.diffVScroller,
        state: BarState.Auto,
        topInsetVp: OrbitTokens.SPACE_XS,
        bottomInsetVp: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_MD
          : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
      })
        .position({ end: LengthMetrics.vp(0), top: LengthMetrics.vp(0) })
        .zIndex(2)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private renderGitBodyState() {
    if (this.diffModeState === 'loading' && this.flatDiffRows.length === 0) {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Blank()
        OrbitSpinner({
          spinnerSize: 18,
          tone: 'secondary'
        })
        Text(
          this.stagedMode
            ? $r('app.string.git_loading_staged_diff')
            : $r('app.string.git_loading_unstaged_diff')
        )
          .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        Blank()
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    } else if (this.diffModeState === 'unverified' && this.flatDiffRows.length === 0) {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Blank()
        SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
          .fontSize(24)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.statusWarning])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)
          .accessibilityLevel('no')
        Text(
          this.stagedMode
            ? $r('app.string.git_staged_unverified')
            : $r('app.string.git_unstaged_unverified')
        )
          .attributeModifier(orbitTextBody(ORBIT_COLOR.fgPrimary))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .textAlign(TextAlign.Center)
        Text($r('app.string.git_diff_unconfirmed_notice'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .textAlign(TextAlign.Center)
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        Button($r('app.string.git_refresh_diff'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
          )
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 6, bottom: 6 })
          .accessibilityText($r('app.string.git_refresh_diff'))
          .onClick(() => {
            this.reloadScopedGit(true, true);
          })
        Blank()
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    } else if (this.flatDiffRows.length === 0) {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Blank()
        SymbolGlyph($r('sys.symbol.checkmark_circle'))
          .fontSize(26)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.fgMuted])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)
          .accessibilityLevel('no')
        Text($r('app.string.git_working_tree_clean_scope'))
          .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        Blank()
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    } else {
      this.renderScopedDiffList()
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_XS }) {
      // Header bar: branch + Unstaged/Staged + Collapse All + Refresh
      Row({ space: OrbitTokens.SPACE_XS }) {
        Column({ space: 2 }) {
          Text(this.branchText.length > 0 ? this.branchText : $r('app.string.git_working_tree_default'))
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(
            this.stagedMode
              ? $r('app.string.git_header_staged_count', this.diffFiles.length)
              : $r('app.string.git_header_unstaged_count', this.diffFiles.length)
          )
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxLines(1)
        }
        .alignItems(HorizontalAlign.Start)
        .constraintSize({ minWidth: 0 })
        .clip(true)
        .layoutWeight(1)

        Button(
          this.stagedMode ? $r('app.string.git_mode_staged') : $r('app.string.git_mode_unstaged'),
          { type: ButtonType.Capsule, stateEffect: true }
        )
          .attributeModifier(
            orbitButtonMeta(
              this.stagedMode ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgPrimary,
              this.stagedMode ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.subtleSurface
            )
          )
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: 112 })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
          .flexShrink(0)
          .accessibilitySelected(this.stagedMode)
          .onClick(() => {
            this.stagedMode = !this.stagedMode;
            this.resetDiffHorizontalScroll();
            this.store.sidePanelStore.updateTabGitStaged(
              this.effectiveScopeKey(),
              this.tab.tabId,
              this.stagedMode
            );
            this.reloadScopedGit(true, false);
          })

        if (this.diffFiles.length > 0) {
          Button(
            this.allCodeCollapsed ? $r('app.string.action_expand') : $r('app.string.action_collapse'),
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface))
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: 96 })
            .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
            .flexShrink(0)
            .onClick(() => {
              this.toggleCollapseExpandAll();
            })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(16)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.iconPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
            .accessibilityLevel('no')
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .accessibilityText($r('app.string.git_refresh_review_aria'))
        .onClick(() => {
          this.reloadScopedGit(true);
          void this.refreshCollabStatus();
        })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      // Action strip: Stage/Unstage All, Commit, Push, PR, Stash Save, Stash Pop (native dynamic fadingEdge)
      Scroll(this.gitActionScroller) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Button(
            this.stagedMode ? $r('app.string.git_unstage_all') : $r('app.string.git_stage_all'),
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .attributeModifier(
              orbitButtonMeta(
                this.totalWorkingTreeChangeCount > 0 ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgMuted,
                ORBIT_COLOR.listCard
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .enabled(
              !this.writeBusy &&
              this.totalWorkingTreeChangeCount > 0 &&
              this.tab.hostId.length > 0 &&
              (this.tab.cwd ?? '').length > 0
            )
            .onClick(() => {
              if (this.stagedMode) {
                void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                  this.store.gitUnstageScopedPaths(h, c, [], true)
                );
              } else {
                void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                  this.store.gitStageScopedPaths(h, c, [], true)
                );
              }
            })

          Button($r('app.string.git_commit'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(
                this.showCommitPanel ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgPrimary,
                this.showCommitPanel ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.listCard
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .accessibilitySelected(this.showCommitPanel)
            .onClick(() => {
              this.showCommitPanel = !this.showCommitPanel;
              if (this.showCommitPanel) {
                this.showPrPanel = false;
                this.showPushPanel = false;
                this.showStashListPanel = false;
              }
            })

          Button($r('app.string.git_push'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(
                this.showPushPanel ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgPrimary,
                this.showPushPanel ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.listCard
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .accessibilitySelected(this.showPushPanel)
            .enabled(!this.writeBusy && this.tab.hostId.length > 0 && (this.tab.cwd ?? '').length > 0)
            .onClick(() => {
              this.showPushPanel = !this.showPushPanel;
              if (this.showPushPanel) {
                this.showCommitPanel = false;
                this.showPrPanel = false;
                this.showStashListPanel = false;
              }
            })

          Button($r('app.string.git_pr_section'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(
                this.showPrPanel ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgPrimary,
                this.showPrPanel ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.listCard
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .accessibilitySelected(this.showPrPanel)
            .onClick(() => {
              this.showPrPanel = !this.showPrPanel;
              if (this.showPrPanel) {
                this.showCommitPanel = false;
                this.showPushPanel = false;
                this.showStashListPanel = false;
                void this.refreshCollabStatus();
              }
            })

          Button($r('app.string.git_stash_save'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(
                this.totalWorkingTreeChangeCount > 0 ? ORBIT_COLOR.fgSecondary : ORBIT_COLOR.fgMuted,
                ORBIT_COLOR.listCard
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .enabled(
              !this.writeBusy &&
              this.totalWorkingTreeChangeCount > 0 &&
              this.tab.hostId.length > 0 &&
              (this.tab.cwd ?? '').length > 0
            )
            .onClick(() => {
              this.requestStashWithConfirm();
            })

          if (this.collabData.stashes.length > 0) {
            Button(
              $r('app.string.git_stashes_count', this.collabData.stashes.length),
              { type: ButtonType.Capsule, stateEffect: true }
            )
              .attributeModifier(
                orbitButtonMeta(
                  this.showStashListPanel ? ORBIT_COLOR.onAccent : ORBIT_COLOR.accentPrimary,
                  this.showStashListPanel
                    ? ORBIT_COLOR.accentPrimaryFill
                    : ORBIT_COLOR.accentPrimarySoft
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
              .accessibilitySelected(this.showStashListPanel)
              .enabled(!this.writeBusy)
              .onClick(() => {
                this.showStashListPanel = !this.showStashListPanel;
                if (this.showStashListPanel) {
                  this.showCommitPanel = false;
                  this.showPrPanel = false;
                  this.showPushPanel = false;
                }
              })
          }
        }
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_XL })
      }
      .align(Alignment.Start)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
      .width('100%')
      .onTouch((event: TouchEvent): void => {
        handleOrbitHorizontalScrollTouch(event, this.gitActionScroller, this.ignoreDrawerArbiter);
      })
      .onWillScroll(
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
          return handleOrbitHorizontalWillScroll(
            xOffset,
            scrollState,
            scrollSource,
            this.gitActionScroller,
            false,
            this.ignoreDrawerArbiter
          );
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        handleOrbitHorizontalDidScroll(xOffset, scrollState, this.ignoreDrawerArbiter);
      })

      // Conflicts / Rebase Alert Strip
      if (
        this.collabData.conflicts.length > 0 ||
        (this.collabData.rebaseStatus !== null && this.collabData.rebaseStatus.in_progress)
      ) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
              .fontSize(14)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.statusDanger])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
              .accessibilityLevel('no')
            if (this.collabData.conflicts.length > 0) {
              Text() {
                Span($r('app.string.git_conflicts_detected'))
                  .font(orbitSpanMetaFont(FontWeight.Bold))
                  .fontColor(ORBIT_COLOR.statusDanger)
                Span(` (${this.collabData.conflicts.length})`)
                  .font(orbitSpanMetaFont(FontWeight.Bold))
                  .fontColor(ORBIT_COLOR.statusDanger)
              }
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger, FontWeight.Bold))
                .fontFeature('"tnum" 1')
                .layoutWeight(1)
            } else {
              Text($r('app.string.git_rebase_in_progress'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger, FontWeight.Bold))
                .layoutWeight(1)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Flex({
            wrap: FlexWrap.Wrap,
            alignItems: ItemAlign.Center,
            space: {
              main: LengthMetrics.vp(OrbitTokens.SPACE_XS),
              cross: LengthMetrics.vp(OrbitTokens.SPACE_XS)
            }
          }) {
            Button($r('app.string.git_rebase_continue'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
              .enabled(!this.writeBusy)
              .onClick(() => {
                void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                  this.store.gitRebaseContinueScoped(h, c)
                );
              })
            Button($r('app.string.git_rebase_abort'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(ORBIT_COLOR.statusDanger, ORBIT_COLOR.listCard))
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
              .enabled(!this.writeBusy)
              .onClick(() => {
                void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                  this.store.gitRebaseAbortScoped(h, c)
                );
              })
          }
          .width('100%')
        }
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .backgroundColor(ORBIT_COLOR.statusDangerSoft)
        .borderRadius(OrbitTokens.RADIUS_MD)
      }

      // Two-Step Destructive Discard Confirmation Dialog (requires exact filename input)
      if (this.discardTargetPath.length > 0) {
        Scroll() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.git_discard_title'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.statusDanger, FontWeight.Bold))
              .width('100%')
            Text($r('app.string.git_discard_warning', this.discardTargetPath))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
              .width('100%')

            TextInput({
              placeholder: $r('app.string.git_discard_input_placeholder'),
              text: this.discardConfirmInput
            })
              .attributeModifier(
                orbitInputMono(
                  ORBIT_COLOR.fgPrimary,
                  ORBIT_COLOR.fgMuted,
                  ORBIT_COLOR.recessed
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
              .borderRadius(OrbitTokens.RADIUS_MD)
              .width('100%')
              .onFocus(() => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur(() => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((val: string) => {
                this.discardConfirmInput = val;
              })

            Row({ space: OrbitTokens.SPACE_SM }) {
              Toggle({ type: ToggleType.Switch, isOn: this.discardIncludeUntracked })
                .selectedColor(ORBIT_COLOR.statusDanger)
                .switchPointColor(orbitSwitchPointColor(this.discardIncludeUntracked))
                .accessibilityText($r('app.string.git_discard_include_untracked'))
                .onChange((on: boolean) => {
                  this.discardIncludeUntracked = on;
                })
              Text($r('app.string.git_discard_include_untracked'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                .layoutWeight(1)
                .padding({ top: 6, bottom: 6 })
                .onClick(() => {
                  this.discardIncludeUntracked = !this.discardIncludeUntracked;
                })
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .alignItems(VerticalAlign.Center)

            Row({ space: OrbitTokens.SPACE_XS }) {
              Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .onClick(() => {
                  this.discardTargetPath = '';
                  this.discardConfirmInput = '';
                })

              Button($r('app.string.git_discard_confirm_action'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.statusDanger))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .enabled(this.canConfirmDiscard())
                .onClick(() => {
                  dismissHarmonyKeyboard(this.getUIContext());
                  const target = this.discardTargetPath;
                  const includeUntracked = this.discardIncludeUntracked;
                  const tv = this.targetVersion;
                  const tKey = this.currentTargetKey();
                  void this.runScopedWrite(async (h: string, c: string): Promise<boolean> => {
                    const res = await this.store.gitDiscardScopedFiles(h, c, [target], includeUntracked);
                    if (!this.disposed && tv === this.targetVersion && tKey === this.currentTargetKey()) {
                      if (res.ok && res.data !== null) {
                        this.store.showToastResource($r('app.string.git_discard_success', res.data), false);
                        this.store.triggerHapticPreset('warning');
                      } else {
                        this.store.showToastResource(
                          res.errorDetail.length > 0
                            ? $r('app.string.git_discard_failed_detail', res.errorDetail)
                            : $r('app.string.git_discard_failed'),
                          true,
                          res.errorDetail
                        );
                      }
                    }
                    return res.ok;
                  }).then((ok: boolean) => {
                    if (ok && !this.disposed && tv === this.targetVersion && tKey === this.currentTargetKey()) {
                      this.discardTargetPath = '';
                      this.discardConfirmInput = '';
                      this.discardIncludeUntracked = false;
                    }
                  });
                })
            }
            .width('100%')
            .justifyContent(FlexAlign.End)
            .alignItems(VerticalAlign.Center)
          }
          .padding(OrbitTokens.SPACE_SM)
          .width('100%')
        }
        .constraintSize({ maxHeight: this.store.keyboardHeightVp > 0 ? 220 : 360 })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .backgroundColor(ORBIT_COLOR.statusDangerSoft)
        .borderRadius(OrbitTokens.RADIUS_MD)
      }

      // Collapsible Push Panel
      if (this.showPushPanel) {
        Scroll() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            Row({ space: OrbitTokens.SPACE_XS }) {
              TextInput({
                placeholder: $r('app.string.git_push_remote_placeholder'),
                text: this.pushRemoteInput
              })
                .attributeModifier(
                  orbitInputMono(
                    ORBIT_COLOR.fgPrimary,
                    ORBIT_COLOR.fgMuted,
                    ORBIT_COLOR.recessed
                  )
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .layoutWeight(1)
                .onFocus(() => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur(() => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string) => {
                  this.pushRemoteInput = val;
                })

              TextInput({
                placeholder: $r('app.string.git_push_branch_placeholder'),
                text: this.pushBranchInput
              })
                .attributeModifier(
                  orbitInputMono(
                    ORBIT_COLOR.fgPrimary,
                    ORBIT_COLOR.fgMuted,
                    ORBIT_COLOR.recessed
                  )
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .layoutWeight(1)
                .onFocus(() => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur(() => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string) => {
                  this.pushBranchInput = val;
                })
            }
            .width('100%')

            Row({ space: OrbitTokens.SPACE_SM }) {
              Toggle({ type: ToggleType.Switch, isOn: this.pushSetUpstream })
                .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                .switchPointColor(orbitSwitchPointColor(this.pushSetUpstream))
                .accessibilityText($r('app.string.git_push_set_upstream'))
                .onChange((on: boolean) => {
                  this.pushSetUpstream = on;
                })
              Text($r('app.string.git_push_set_upstream'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                .layoutWeight(1)
                .padding({ top: 6, bottom: 6 })
                .onClick(() => {
                  this.pushSetUpstream = !this.pushSetUpstream;
                })

              Button($r('app.string.git_push'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .enabled(!this.writeBusy)
                .onClick(() => {
                  dismissHarmonyKeyboard(this.getUIContext());
                  const remote = this.pushRemoteInput.trim().length > 0 ? this.pushRemoteInput.trim() : null;
                  const branch = this.pushBranchInput.trim().length > 0 ? this.pushBranchInput.trim() : null;
                  const setUpstream = this.pushSetUpstream;
                  const tv = this.targetVersion;
                  const tKey = this.currentTargetKey();
                  void this.runScopedWrite(async (h: string, c: string): Promise<boolean> => {
                    const res = await this.store.gitPushScoped(
                      h,
                      c,
                      remote,
                      branch,
                      setUpstream
                    );
                    if (!this.disposed && tv === this.targetVersion && tKey === this.currentTargetKey()) {
                      if (res.ok && res.data !== null) {
                        this.store.showToastResource(
                          $r('app.string.git_push_success', res.data.branch, res.data.remote),
                          false
                        );
                        this.store.triggerHapticPreset('action');
                      } else {
                        this.store.showToastResource(
                          res.errorDetail.length > 0
                            ? $r('app.string.git_push_failed_detail', res.errorDetail)
                            : $r('app.string.git_push_failed'),
                          true,
                          res.errorDetail
                        );
                      }
                    }
                    return res.ok;
                  }).then((ok: boolean) => {
                    if (ok && !this.disposed && tv === this.targetVersion && tKey === this.currentTargetKey()) {
                      this.showPushPanel = false;
                    }
                  });
                })
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .alignItems(VerticalAlign.Center)
          }
          .padding(OrbitTokens.SPACE_SM)
          .width('100%')
        }
        .constraintSize({ maxHeight: this.store.keyboardHeightVp > 0 ? 220 : 320 })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      }

      // Collapsible Stash List Panel (bounded scroll container prevents overflow)
      if (this.showStashListPanel && this.collabData.stashes.length > 0) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.git_stash_list_title'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Bold))
            .width('100%')
          Scroll() {
            Column({ space: OrbitTokens.SPACE_XS }) {
              ForEach(
                this.collabData.stashes,
                (entry: GitStashEntryDto) => {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Column({ space: 2 }) {
                      Text(entry.stash_ref)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.accentPrimary, FontWeight.Bold))
                        .fontFeature('"tnum" 1')
                        .maxLines(1)
                      Text(entry.message)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                    .accessibilityGroup(true)

                    Button($r('app.string.git_stash_pop'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.accentPrimarySoft)
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                      .enabled(!this.writeBusy)
                      .onClick(() => {
                        void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                          this.store.gitPopScopedStash(h, c, entry.stash_ref, entry.oid ?? null)
                        );
                      })
                  }
                  .width('100%')
                  .padding({ top: 4, bottom: 4 })
                  .alignItems(VerticalAlign.Center)
                },
                (entry: GitStashEntryDto): string => `gst_${entry.stash_ref}_${entry.oid ?? ''}`
              )
            }
            .width('100%')
          }
          .constraintSize({ maxHeight: this.store.keyboardHeightVp > 0 ? 150 : 220 })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          .width('100%')
        }
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      }

      // Collapsible Commit Panel
      if (this.showCommitPanel) {
        Scroll() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            TextArea({
              placeholder: $r('app.string.git_commit_placeholder'),
              text: this.commitMessageInput
            })
              .fontSize(OrbitTokens.FONT_META)
              .fontColor(ORBIT_COLOR.fgPrimary)
              .placeholderColor(ORBIT_COLOR.fgMuted)
              .backgroundColor(ORBIT_COLOR.recessed)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              .padding(OrbitTokens.SPACE_SM)
              .width('100%')
              .constraintSize({ minHeight: 60, maxHeight: 110 })
              .onFocus(() => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur(() => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((val: string) => {
                this.commitMessageInput = val;
                this.commitDraftVersion += 1;
                this.store.setGitCommitDraft(this.currentTargetKey(), val);
              })

            Row({ space: OrbitTokens.SPACE_SM }) {
              Toggle({ type: ToggleType.Switch, isOn: this.commitAmend })
                .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                .switchPointColor(orbitSwitchPointColor(this.commitAmend))
                .accessibilityText($r('app.string.git_amend'))
                .onChange((on: boolean) => {
                  this.commitAmend = on;
                  this.commitDraftVersion += 1;
                })
              Text($r('app.string.git_amend'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                .layoutWeight(1)
                .padding({ top: 6, bottom: 6 })
                .onClick(() => {
                  this.commitAmend = !this.commitAmend;
                  this.commitDraftVersion += 1;
                })
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .alignItems(VerticalAlign.Center)

            Flex({
              wrap: FlexWrap.Wrap,
              justifyContent: FlexAlign.End,
              alignItems: ItemAlign.Center,
              space: {
                main: LengthMetrics.vp(OrbitTokens.SPACE_XS),
                cross: LengthMetrics.vp(OrbitTokens.SPACE_XS)
              }
            }) {
              Button($r('app.string.git_generate_message'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.accentPrimarySoft))
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .enabled(!this.writeBusy)
                .onClick(() => {
                  const host = this.tab.hostId.trim();
                  const cwd = nonBlankPath(this.tab.cwd);
                  const targetKey = this.currentTargetKey();
                  const tv = this.targetVersion;
                  const draftVer = this.commitDraftVersion;
                  this.writeSeq += 1;
                  const wSeq = this.writeSeq;
                  this.writeBusy = true;
                  this.store.gitGenerateScopedCommitMessage(host, cwd).then((msg: string) => {
                    if (!this.disposed && tv === this.targetVersion && wSeq === this.writeSeq && targetKey === this.currentTargetKey()) {
                      this.writeBusy = false;
                      // Fill generated message ONLY if the user did not edit commit text while in flight (R3-P1-7).
                      if (msg.length > 0 && draftVer === this.commitDraftVersion) {
                        this.commitMessageInput = msg;
                        this.commitDraftVersion += 1;
                        this.store.setGitCommitDraft(targetKey, msg);
                      }
                    }
                  });
                })

              Button($r('app.string.git_commit'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .enabled(!this.writeBusy && this.commitMessageInput.trim().length > 0)
                .onClick(() => {
                  dismissHarmonyKeyboard(this.getUIContext());
                  const msg = this.commitMessageInput;
                  const amend = this.commitAmend;
                  const targetKey = this.currentTargetKey();
                  const tv = this.targetVersion;
                  const draftVer = this.commitDraftVersion;
                  void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                    this.store.gitCommitScoped(h, c, msg, amend)
                  ).then((ok: boolean) => {
                    if (
                      ok &&
                      !this.disposed &&
                      tv === this.targetVersion &&
                      targetKey === this.currentTargetKey() &&
                      draftVer === this.commitDraftVersion
                    ) {
                      this.commitMessageInput = '';
                      this.store.setGitCommitDraft(targetKey, '');
                      this.commitAmend = false;
                      this.showCommitPanel = false;
                      this.commitDraftVersion += 1;
                    }
                  });
                })
            }
            .width('100%')
          }
          .padding(OrbitTokens.SPACE_SM)
          .width('100%')
        }
        .constraintSize({ maxHeight: this.store.keyboardHeightVp > 0 ? 220 : 340 })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      }

      // Collapsible PR Panel
      if (this.showPrPanel) {
        Scroll() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            if (
              this.collabData.prStatus !== null &&
              this.collabData.prStatus.number !== undefined &&
              this.collabData.prStatus.number !== null
            ) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                Text(`#${this.collabData.prStatus.number} ${this.collabData.prStatus.title ?? ''}`)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                  .fontFeature('"tnum" 1')
                  .maxLines(2)
                  .layoutWeight(1)
                Text((this.collabData.prStatus.state ?? 'OPEN').toUpperCase())
                  .attributeModifier(
                    orbitTextMeta(
                      resolvePrStateFgColor(
                        this.collabData.prStatus.state,
                        this.collabData.prStatus.is_draft
                      ),
                      FontWeight.Medium
                    )
                  )
                  .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                  .backgroundColor(
                    resolvePrStateBgColor(
                      this.collabData.prStatus.state,
                      this.collabData.prStatus.is_draft
                    )
                  )
                  .borderRadius(999)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              if ((this.collabData.prStatus.url ?? '').length > 0) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text(
                    `${this.collabData.prStatus.passing_checks ?? 0} passing · ${this.collabData.prStatus.failing_checks ?? 0} failing`
                  )
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                    .fontFeature('"tnum" 1')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minWidth: 0 })
                    .layoutWeight(1)
                  Button($r('app.string.action_open'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface))
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .flexShrink(0)
                    .onClick(() => {
                      const prUrl = (this.collabData.prStatus?.url ?? '').trim();
                      if (prUrl.length > 0) {
                        openExternalLinkSmart(
                          this.getUIContext().getHostContext(),
                          prUrl,
                          (url: string): void => {
                            this.store.openExternalBrowserUrl(url);
                          }
                        );
                      }
                    })
                  Button($r('app.string.action_copy'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .flexShrink(0)
                    .onClick(() => {
                      this.store.copyToClipboard(
                        this.collabData.prStatus?.url ?? '',
                        $r('app.string.stage_copied_link')
                      );
                    })
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)
              }
            } else {
              TextInput({
                placeholder: $r('app.string.git_pr_title_placeholder'),
                text: this.prTitleInput
              })
                .attributeModifier(
                  orbitInputSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.fgMuted, ORBIT_COLOR.recessed)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .width('100%')
                .onFocus(() => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur(() => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string) => {
                  this.prTitleInput = val;
                  this.prDraftVersion += 1;
                })

              TextArea({
                placeholder: $r('app.string.git_pr_body_placeholder'),
                text: this.prBodyInput
              })
                .fontSize(OrbitTokens.FONT_META)
                .fontColor(ORBIT_COLOR.fgPrimary)
                .placeholderColor(ORBIT_COLOR.fgMuted)
                .backgroundColor(ORBIT_COLOR.recessed)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .padding(OrbitTokens.SPACE_SM)
                .width('100%')
                .constraintSize({ minHeight: 52, maxHeight: 96 })
                .onFocus(() => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur(() => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string) => {
                  this.prBodyInput = val;
                  this.prDraftVersion += 1;
                })

              Row({ space: OrbitTokens.SPACE_SM }) {
                Toggle({ type: ToggleType.Switch, isOn: this.prDraft })
                  .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                  .switchPointColor(orbitSwitchPointColor(this.prDraft))
                  .accessibilityText($r('app.string.git_pr_draft'))
                  .onChange((on: boolean) => {
                    this.prDraft = on;
                    this.prDraftVersion += 1;
                  })
                Text($r('app.string.git_pr_draft'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                  .layoutWeight(1)
                  .padding({ top: 6, bottom: 6 })
                  .onClick(() => {
                    this.prDraft = !this.prDraft;
                    this.prDraftVersion += 1;
                  })
                Button($r('app.string.git_create_pr'), { type: ButtonType.Capsule, stateEffect: true })
                  .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                  .enabled(!this.writeBusy && this.prTitleInput.trim().length > 0)
                  .onClick(() => {
                    dismissHarmonyKeyboard(this.getUIContext());
                    const host = this.tab.hostId.trim();
                    const cwd = nonBlankPath(this.tab.cwd);
                    const title = this.prTitleInput;
                    const body = this.prBodyInput;
                    const draft = this.prDraft;
                    const targetKey = this.currentTargetKey();
                    const tv = this.targetVersion;
                    const prVer = this.prDraftVersion;
                    this.writeSeq += 1;
                    const wSeq = this.writeSeq;
                    this.writeBusy = true;
                    this.store.gitCreateScopedPr(host, cwd, title, body, null, draft).then(
                      (res: GitCreatePrResultDto | null) => {
                        if (!this.disposed && tv === this.targetVersion && wSeq === this.writeSeq && targetKey === this.currentTargetKey()) {
                          this.writeBusy = false;
                          if (res !== null) {
                            if (prVer === this.prDraftVersion) {
                              this.prTitleInput = '';
                              this.prBodyInput = '';
                              this.prDraft = false;
                              this.prDraftVersion += 1;
                            }
                            void this.refreshCollabStatus();
                          }
                        }
                      }
                    );
                  })
              }
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .alignItems(VerticalAlign.Center)
            }
          }
          .padding(OrbitTokens.SPACE_SM)
          .width('100%')
        }
        .constraintSize({ maxHeight: this.store.keyboardHeightVp > 0 ? 220 : 340 })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      }

      Row() {
        Search({ value: this.filterQuery, placeholder: $r('app.string.git_filter_changed_placeholder') })
          .attributeModifier(orbitSearchIcons(ORBIT_COLOR))
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .backgroundColor(ORBIT_COLOR.recessed)
          .fontColor(ORBIT_COLOR.fgPrimary)
          .placeholderColor(ORBIT_COLOR.fgMuted)
          .textFont({ size: OrbitTokens.FONT_SUBHEAD })
          .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD })
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .onFocus(() => {
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur(() => {
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string) => {
            this.filterQuery = val;
            this.resetDiffHorizontalScroll();
          })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })

      if (this.isInlineSidePanelMode) {
        Refresh({ refreshing: $$this.isRefreshing }) {
          this.renderGitBodyState()
        }
        .width('100%')
        .layoutWeight(1)
        .pullToRefresh(true)
        .onRefreshing(() => {
          this.handlePullRefresh();
        })
      } else {
        Column() {
          this.renderGitBodyState()
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}

interface OrbitFileTreeEntry {
  key: string;
  name: string;
  fullPath: string;
  isDir: boolean;
  childFileCount: number;
  icon: OrbitSymbolSource;
}

interface OrbitFileSearchRowVm {
  key: string;
  path: string;
  basename: string;
  displayPath: string;
  hasSlash: boolean;
  icon: OrbitSymbolSource;
}

const HIDDEN_NOISE_DIRS: string[] = [
  '.sqlx',
  '.git',
  'node_modules',
  'target',
  '.next',
  '.cache',
  'dist',
  'build',
  '__pycache__',
  '.venv',
  '.idea',
  '.hvigor',
  'oh_modules',
  '.gradle',
  '.cargo',
  '.pytest_cache',
  '.mypy_cache'
];

const HIDDEN_NOISE_DIR_SET: Set<string> = new Set<string>(HIDDEN_NOISE_DIRS);

function isHiddenOrNoiseFilePath(relPath: string): boolean {
  const len = relPath.length;
  let start = 0;
  while (start < len) {
    const slash = relPath.indexOf('/', start);
    const end = slash >= 0 ? slash : len;
    if (end > start) {
      const seg = relPath.substring(start, end);
      if (HIDDEN_NOISE_DIR_SET.has(seg)) {
        return true;
      }
      // Hide dot-directories (e.g. `.sqlx/...`, `.github/...`) by default, while keeping
      // root dotfiles like `.gitignore` or `.dockerignore` visible when browsing root.
      if (slash >= 0 && relPath.charCodeAt(start) === 46) {
        return true;
      }
      if (seg === '.DS_Store') {
        return true;
      }
    }
    if (slash < 0) {
      break;
    }
    start = slash + 1;
  }
  return false;
}

function middleEllipsizePath(path: string, maxChars: number = 44): string {
  if (path.length <= maxChars) {
    return path;
  }
  const slashIdx = path.lastIndexOf('/');
  if (slashIdx > 0) {
    const tail = path.substring(slashIdx);
    const parent = path.substring(0, slashIdx);
    const budget = Math.max(8, maxChars - tail.length - 1);
    if (parent.length > budget) {
      const headLen = Math.max(4, Math.floor(budget * 0.45));
      const parentTailLen = Math.max(4, budget - headLen);
      return `${parent.substring(0, headLen)}…${parent.substring(parent.length - parentTailLen)}${tail}`;
    }
  }
  const keepHead = Math.max(10, Math.floor((maxChars - 1) * 0.45));
  const keepTail = Math.max(10, maxChars - 1 - keepHead);
  return `${path.substring(0, keepHead)}…${path.substring(path.length - keepTail)}`;
}

function buildDirectoryTreeEntries(
  allFiles: string[],
  currentDir: string,
  showHidden: boolean
): OrbitFileTreeEntry[] {
  const prefix = currentDir.length > 0 ? `${currentDir}/` : '';
  const dirCounts: Map<string, number> = new Map<string, number>();
  const directFiles: OrbitFileTreeEntry[] = [];

  for (let i = 0; i < allFiles.length; i++) {
    const raw = allFiles[i];
    if (!showHidden && isHiddenOrNoiseFilePath(raw)) {
      continue;
    }
    if (prefix.length > 0) {
      if (!raw.startsWith(prefix)) {
        continue;
      }
    }
    const rest = prefix.length > 0 ? raw.substring(prefix.length) : raw;
    if (rest.length === 0) {
      continue;
    }
    const slash = rest.indexOf('/');
    if (slash >= 0) {
      const dirName = rest.substring(0, slash);
      if (dirName.length === 0) {
        continue;
      }
      const prev = dirCounts.get(dirName) ?? 0;
      dirCounts.set(dirName, prev + 1);
    } else {
      directFiles.push({
        key: `file:${raw}`,
        name: rest,
        fullPath: raw,
        isDir: false,
        childFileCount: 0,
        icon: resolveSemanticFileSymbol(rest)
      });
    }
  }

  const dirs: OrbitFileTreeEntry[] = [];
  dirCounts.forEach((count: number, dirName: string) => {
    const fullDir = prefix.length > 0 ? `${prefix}${dirName}` : dirName;
    dirs.push({
      key: `dir:${fullDir}`,
      name: dirName,
      fullPath: fullDir,
      isDir: true,
      childFileCount: count,
      icon: $r('sys.symbol.folder')
    });
  });

  dirs.sort((a: OrbitFileTreeEntry, b: OrbitFileTreeEntry) =>
    a.name.toLowerCase().localeCompare(b.name.toLowerCase())
  );
  directFiles.sort((a: OrbitFileTreeEntry, b: OrbitFileTreeEntry) =>
    a.name.toLowerCase().localeCompare(b.name.toLowerCase())
  );
  return dirs.concat(directFiles);
}

/**
 * Scoped Workspace Files Explorer tab (`kind === 'files'`).
 * - Real hierarchical folder tree with clickable breadcrumbs & folders-first sorting (BUG-006)
 * - Hides dotfile/build-cache directories (`.sqlx`, `.git`, `node_modules`, `target`) by default with toggle
 * - In-place file preview stack so opening files never spams top-level tab pills and preserves search (BUG-009)
 * - Explicit total counts & pagination (no silent 200-file truncation)
 */
@ComponentV2
export struct OrbitScopedFilesTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;
  @Event onPreviewStateChange: (previewing: boolean) => void = (_previewing: boolean) => {};

  @Local private files: string[] = [];
  @Local private query: string = '';
  @Local private currentDir: string = '';
  @Local private showHiddenFiles: boolean = false;
  @Local private activePreviewPath: string = '';

  private lastTargetKey: string = '';
  private lastOpenNonce: number = 0;
  private loadSeq: number = 0;
  private disposed: boolean = false;
  private lastAutoScrolledBreadcrumbDir: string = '';
  private lastBreadcrumbRowWidthVp: number = 0;
  private listScroller: Scroller = new Scroller();
  private filesBreadcrumbScroller: Scroller = new Scroller();
  @Local private store: OrbitHarmonyStore = orbitRuntime();

  private setActivePreviewPath(nextPath: string): void {
    const prevActive = this.activePreviewPath.length > 0;
    this.activePreviewPath = nextPath;
    const nextActive = nextPath.length > 0;
    if (prevActive !== nextActive) {
      this.onPreviewStateChange(nextActive);
    }
  }

  private effectiveScopeKey(): string {
    const clean = this.scopeKey.trim();
    return clean.length > 0 ? clean : this.store.sidePanelStore.activeScopeKey;
  }

  private currentTargetKey(): string {
    const cwd = this.tab.cwd !== null ? this.tab.cwd : '';
    return encodeSidePanelKeyTuple(['files', this.scopeKey, this.tab.tabId, this.tab.hostId, cwd]);
  }

  private registerDirBackHandler(): void {
    if (this.activePreviewPath.length > 0) {
      // FileViewer child owns the back handler while previewing a file.
      return;
    }
    this.store.registerFileViewerBackHandler((): boolean => {
      if (this.currentDir.length > 0) {
        this.navigateUpDirectory();
        return true;
      }
      if (this.query.trim().length > 0) {
        this.updateQuery('');
        return true;
      }
      return false;
    });
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastTargetKey = this.currentTargetKey();
    this.lastOpenNonce = this.tab.openNonce ?? 0;
    const key = this.lastTargetKey;
    this.query = this.store.getFilesSearchQuery(key);
    this.currentDir = this.store.getFilesCurrentDir(key);
    this.reloadFiles(true);
    this.registerDirBackHandler();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.loadSeq += 1;
    if (this.activePreviewPath.length > 0) {
      this.onPreviewStateChange(false);
    }
    this.store.registerFileViewerBackHandler(null);
  }

  @Monitor('tab', 'scopeKey', 'store.gitPanelRevision', 'store.panelDataRevision')
  onTabChanged(_mon: IMonitor): void {
    const nextKey = this.currentTargetKey();
    const nextOpenNonce = this.tab.openNonce ?? 0;
    if (nextKey !== this.lastTargetKey) {
      this.lastTargetKey = nextKey;
      this.lastOpenNonce = nextOpenNonce;
      this.loadSeq += 1;
      this.files = [];
      this.query = this.store.getFilesSearchQuery(nextKey);
      this.currentDir = this.store.getFilesCurrentDir(nextKey);
      this.lastAutoScrolledBreadcrumbDir = '';
      this.lastBreadcrumbRowWidthVp = 0;
      this.setActivePreviewPath('');
      this.reloadFiles(true);
      this.registerDirBackHandler();
      return;
    }
    const reopenedFresh = nextOpenNonce > 0 && nextOpenNonce !== this.lastOpenNonce;
    this.lastOpenNonce = nextOpenNonce;
    this.reloadFiles(reopenedFresh);
  }

  private updateQuery(val: string): void {
    this.query = val;
    this.store.setFilesSearchQuery(this.currentTargetKey(), val);
  }

  private navigateToDirectory(dir: string): void {
    this.currentDir = dir;
    this.store.setFilesCurrentDir(this.currentTargetKey(), dir);
    this.registerDirBackHandler();
    try {
      this.listScroller.scrollEdge(Edge.Top);
    } catch (_err) {
      // Ignore if list is unmounted.
    }
  }

  private navigateUpDirectory(): void {
    if (this.currentDir.length === 0) {
      return;
    }
    const idx = this.currentDir.lastIndexOf('/');
    this.navigateToDirectory(idx >= 0 ? this.currentDir.substring(0, idx) : '');
  }

  private reloadFiles(triggerRemote: boolean): void {
    const host = this.tab.hostId.trim();
    const cwd = nonBlankPath(this.tab.cwd);
    if (host.length === 0 || cwd.length === 0) {
      this.files = [];
      return;
    }
    this.files = this.store.loadScopedWorkspaceFiles(host, cwd, triggerRemote);
  }

  @Computed
  get hiddenFileCount(): number {
    let hidden = 0;
    for (let i = 0; i < this.files.length; i++) {
      if (isHiddenOrNoiseFilePath(this.files[i])) {
        hidden += 1;
      }
    }
    return hidden;
  }

  @Computed
  get isSearching(): boolean {
    return this.query.trim().length > 0;
  }

  @Computed
  get breadcrumbSegments(): string[] {
    if (this.currentDir.length === 0) {
      return [];
    }
    return this.currentDir.split('/').filter((s: string) => s.length > 0);
  }

  @Computed
  get allSearchMatchRows(): OrbitFileSearchRowVm[] {
    const q = this.query.trim().toLowerCase();
    if (q.length === 0) {
      return [];
    }
    const includeHidden = this.showHiddenFiles || q.startsWith('.');
    const out: OrbitFileSearchRowVm[] = [];
    for (let i = 0; i < this.files.length; i++) {
      const p = this.files[i];
      if (!includeHidden && isHiddenOrNoiseFilePath(p)) {
        continue;
      }
      if (p.toLowerCase().indexOf(q) >= 0) {
        const base = basenameOfPath(p);
        const hasSlash = p.indexOf('/') >= 0;
        out.push({
          key: `sf_search_${p}`,
          path: p,
          basename: base,
          displayPath: hasSlash ? middleEllipsizePath(p, 44) : '',
          hasSlash: hasSlash,
          icon: resolveSemanticFileSymbol(base)
        });
      }
    }
    return out;
  }

  @Computed
  get allDirectoryEntries(): OrbitFileTreeEntry[] {
    return buildDirectoryTreeEntries(this.files, this.currentDir, this.showHiddenFiles);
  }

  @Computed
  get inPlacePreviewTab(): OrbitSidePanelTab {
    const cwd = this.tab.cwd !== null ? this.tab.cwd : '';
    return {
      tabId: canonicalFileTabId(this.tab.hostId, cwd, this.activePreviewPath),
      kind: 'file',
      hostId: this.tab.hostId,
      agentId: this.tab.agentId,
      cwd: this.tab.cwd,
      path: this.activePreviewPath,
      parentHostId: this.tab.parentHostId,
      parentAgentId: this.tab.parentAgentId,
      title: basenameOfPath(this.activePreviewPath),
      closable: true
    };
  }

  private breadcrumbPrefixAt(segIndex: number): string {
    return this.breadcrumbSegments.slice(0, segIndex + 1).join('/');
  }

  build() {
    if (this.activePreviewPath.length > 0) {
      Column() {
        OrbitScopedFileViewerTabView({
          tab: this.inPlacePreviewTab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode,
          inPlaceBackMode: true,
          onBackToFiles: () => {
            this.setActivePreviewPath('');
            this.registerDirBackHandler();
          }
        })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(ORBIT_COLOR.canvas)
    } else {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Column({ space: 2 }) {
            if (!this.compactSheetMode) {
              Text($r('app.string.files_panel_title'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                .maxLines(1)
            }
            Text(
              this.tab.cwd !== null && this.tab.cwd.length > 0
                ? $r(
                  'app.string.files_header_summary',
                  basenameOfPath(this.tab.cwd),
                  this.files.length - (this.showHiddenFiles ? 0 : this.hiddenFileCount)
                )
                : $r('app.string.files_no_directory')
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          if (this.hiddenFileCount > 0) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                SymbolGlyph(this.showHiddenFiles ? $r('sys.symbol.eye') : $r('sys.symbol.eye_slash'))
                  .fontSize(14)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([
                    this.showHiddenFiles ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgSecondary
                  ])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .flexShrink(0)
                  .accessibilityLevel('no')
                Text(`${this.hiddenFileCount}`)
                  .attributeModifier(
                    orbitTextMeta(
                      this.showHiddenFiles ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgSecondary,
                      FontWeight.Medium
                    )
                  )
                  .fontFeature('"tnum" 1')
                  .maxLines(1)
              }
              .alignItems(VerticalAlign.Center)
            }
            .backgroundColor(
              this.showHiddenFiles ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.subtleSurface
            )
            .constraintSize({ minWidth: OrbitTokens.HIT_COMPACT, minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
            .accessibilityText(
              this.showHiddenFiles
                ? $r('app.string.files_hide_dotfiles')
                : $r('app.string.files_show_dotfiles', this.hiddenFileCount)
            )
            .accessibilitySelected(this.showHiddenFiles)
            .onClick(() => {
              this.showHiddenFiles = !this.showHiddenFiles;
            })
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)

        Row() {
          Search({ value: this.query, placeholder: $r('app.string.files_filter_placeholder') })
            .attributeModifier(orbitSearchIcons(ORBIT_COLOR))
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .backgroundColor(ORBIT_COLOR.recessed)
            .fontColor(ORBIT_COLOR.fgPrimary)
            .placeholderColor(ORBIT_COLOR.fgMuted)
            .textFont({ size: OrbitTokens.FONT_SUBHEAD })
            .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD })
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string) => {
              this.updateQuery(val);
            })
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .alignItems(VerticalAlign.Center)

        // Minimalist inline directory breadcrumb trail in Browse Mode (parity with DirectoryBrowserSheet)
        if (!this.isSearching && (this.currentDir.length > 0 || this.files.length > 0)) {
          Scroll(this.filesBreadcrumbScroller) {
            Row({ space: 4 }) {
              if (this.currentDir.length === 0) {
                Text(
                  this.tab.cwd !== null && this.tab.cwd.length > 0
                    ? basenameOfPath(this.tab.cwd)
                    : $r('app.string.files_root_dir')
                )
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                  .padding({ left: 0, right: 2, top: 6, bottom: 6 })
              } else {
                Button(
                  this.tab.cwd !== null && this.tab.cwd.length > 0
                    ? basenameOfPath(this.tab.cwd)
                    : $r('app.string.files_root_dir'),
                  { type: ButtonType.Normal, stateEffect: true }
                )
                  .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, Color.Transparent))
                  .constraintSize({ minWidth: 32, minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: 6, right: 6, top: 6, bottom: 6 })
                  .margin({ left: -6 })
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .onClick(() => {
                    this.navigateToDirectory('');
                  })
              }

              ForEach(
                this.breadcrumbSegments,
                (seg: string, idx: number) => {
                  Row({ space: 4 }) {
                    Text('/')
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                      .opacity(0.55)
                    if (idx === this.breadcrumbSegments.length - 1) {
                      Text(seg)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .padding({ left: 2, right: 2, top: 6, bottom: 6 })
                    } else {
                      Button(seg, { type: ButtonType.Normal, stateEffect: true })
                        .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, Color.Transparent))
                        .constraintSize({ minWidth: 32, minHeight: OrbitTokens.HIT_COMPACT })
                        .padding({ left: 6, right: 6, top: 6, bottom: 6 })
                        .borderRadius(OrbitTokens.RADIUS_SM)
                        .onClick(() => {
                          this.navigateToDirectory(this.breadcrumbPrefixAt(idx));
                        })
                    }
                  }
                  .alignItems(VerticalAlign.Center)
                },
                (seg: string, idx: number): string => `crumb_${idx}_${seg}`
              )
            }
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_LG })
            .alignItems(VerticalAlign.Center)
            .onAreaChange((_oldArea: Area, newArea: Area): void => {
              const newW = Number(newArea.width);
              if (
                Number.isFinite(newW) &&
                newW > 0 &&
                (this.currentDir !== this.lastAutoScrolledBreadcrumbDir ||
                  Math.abs(newW - this.lastBreadcrumbRowWidthVp) >= 2)
              ) {
                this.lastAutoScrolledBreadcrumbDir = this.currentDir;
                this.lastBreadcrumbRowWidthVp = newW;
                try {
                  this.filesBreadcrumbScroller.scrollEdge(Edge.End);
                } catch (_err) {
                  // Ignore if breadcrumb Scroll is not mounted.
                }
              }
            })
          }
          .align(Alignment.Start)
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(16) })
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .onTouch((event: TouchEvent): void => {
            handleOrbitHorizontalScrollTouch(event, this.filesBreadcrumbScroller, this.compactSheetMode);
          })
          .onWillScroll(
            (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
              return handleOrbitHorizontalWillScroll(
                xOffset,
                scrollState,
                scrollSource,
                this.filesBreadcrumbScroller,
                false,
                this.compactSheetMode
              );
            }
          )
          .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
            handleOrbitHorizontalDidScroll(xOffset, scrollState, this.compactSheetMode);
          })
        }

        if (this.isSearching) {
          // Search Results Mode across entire workspace
          Row({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.files_search_count', this.allSearchMatchRows.length))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })

          if (this.allSearchMatchRows.length === 0) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Blank()
              SymbolGlyph($r('sys.symbol.magnifyingglass'))
                .fontSize(26)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
                .accessibilityLevel('no')
              Text($r('app.string.files_no_search_matches'))
                .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
              Blank()
            }
            .width('100%')
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Center)
          } else {
            List({ space: OrbitTokens.SPACE_XS, scroller: this.listScroller }) {
              Repeat<OrbitFileSearchRowVm>(this.allSearchMatchRows)
                .each((ri: RepeatItem<OrbitFileSearchRowVm>) => {
                  ListItem() {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        OrbitIcon({
                          icon: ri.item.icon,
                          iconSize: 15,
                          iconColor: ORBIT_COLOR.iconSecondary
                        })
                        Column({ space: 2 }) {
                          Text(ri.item.basename)
                            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          if (ri.item.hasSlash) {
                            Text(ri.item.displayPath)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          }
                        }
                        .alignItems(HorizontalAlign.Start)
                        .layoutWeight(1)
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
                    .borderRadius(OrbitTokens.RADIUS_MD)
                    .attributeModifier(orbitSurface(ORBIT_COLOR.listCard, ORBIT_COLOR.hairline, OrbitTokens.HAIRLINE))
                    .accessibilityGroup(true)
                    .onClick(() => {
                      dismissHarmonyKeyboard(this.getUIContext());
                      if (isDirectImagePreviewPath(ri.item.path)) {
                        this.store.openWorkspaceImagePreview(
                          this.tab.hostId,
                          this.tab.cwd ?? '',
                          ri.item.path,
                          true
                        );
                      } else {
                        this.setActivePreviewPath(ri.item.path);
                      }
                    })
                  }
                })
                .key((row: OrbitFileSearchRowVm): string => row.key)
                .virtualScroll({ totalCount: this.allSearchMatchRows.length })
            }
            .width('100%')
            .layoutWeight(1)
            .cachedCount(6)
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              bottom: this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_MD
                : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
            })
            .scrollBar(BarState.Auto)
            .edgeEffect(EdgeEffect.None)
            .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
            .onWillScroll(
              (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
                if (
                  (this.store.shellStore.isTextInputFocused || this.store.keyboardHeightVp > 0) &&
                  isUserInitiatedScrollSource(scrollSource) &&
                  Math.abs(scrollOffset) > 1
                ) {
                  dismissHarmonyKeyboard(this.getUIContext());
                }
              }
            )
          }
        } else if (this.allDirectoryEntries.length === 0) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Blank()
            SymbolGlyph($r('sys.symbol.folder'))
              .fontSize(26)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.fgMuted])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
              .accessibilityLevel('no')
            Text($r('app.string.files_empty_indexed'))
              .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            if (this.currentDir.length > 0) {
              Button($r('app.string.files_up_one_level'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.accentPrimarySoft))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .onClick(() => {
                  this.navigateUpDirectory();
                })
            }
            Blank()
          }
          .width('100%')
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Center)
        } else {
          // Hierarchical Directory Tree Mode (Folders first, alphabetical, clickable drill-down)
          List({ space: OrbitTokens.SPACE_XS, scroller: this.listScroller }) {
            if (this.currentDir.length > 0) {
              ListItem() {
                Button({ type: ButtonType.Normal, stateEffect: true }) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    SymbolGlyph($r('sys.symbol.chevron_left'))
                      .fontSize(15)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([ORBIT_COLOR.accentPrimary])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .flexShrink(0)
                      .accessibilityLevel('no')
                    Text($r('app.string.files_up_one_level'))
                      .attributeModifier(orbitTextSubhead(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .accessibilityGroup(true)
                .onClick(() => {
                  this.navigateUpDirectory();
                })
              }
            }

            Repeat<OrbitFileTreeEntry>(this.allDirectoryEntries)
              .each((ri: RepeatItem<OrbitFileTreeEntry>) => {
                ListItem() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      if (ri.item.isDir) {
                        SymbolGlyph($r('sys.symbol.folder'))
                          .fontSize(16)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([ORBIT_COLOR.accentPrimary])
                          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                          .flexShrink(0)
                          .accessibilityLevel('no')
                      } else {
                        OrbitIcon({
                          icon: ri.item.icon,
                          iconSize: 16,
                          iconColor: ORBIT_COLOR.iconSecondary
                        })
                      }
                      Text(ri.item.name)
                        .attributeModifier(
                          orbitTextSubhead(
                            ORBIT_COLOR.fgPrimary,
                            ri.item.isDir ? FontWeight.Medium : FontWeight.Normal
                          )
                        )
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                      if (ri.item.isDir) {
                        Text(`${ri.item.childFileCount}`)
                          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                          .fontFeature('"tnum" 1')
                        SymbolGlyph($r('sys.symbol.chevron_right'))
                          .fontSize(14)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([ORBIT_COLOR.fgMuted])
                          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                          .flexShrink(0)
                          .accessibilityLevel('no')
                      }
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(orbitSurface(ORBIT_COLOR.listCard, ORBIT_COLOR.hairline, OrbitTokens.HAIRLINE))
                  .accessibilityGroup(true)
                  .onClick(() => {
                    dismissHarmonyKeyboard(this.getUIContext());
                    if (ri.item.isDir) {
                      this.navigateToDirectory(ri.item.fullPath);
                    } else if (isDirectImagePreviewPath(ri.item.fullPath)) {
                      this.store.openWorkspaceImagePreview(
                        this.tab.hostId,
                        this.tab.cwd ?? '',
                        ri.item.fullPath,
                        true
                      );
                    } else {
                      this.setActivePreviewPath(ri.item.fullPath);
                    }
                  })
                }
              })
              .key((entry: OrbitFileTreeEntry): string => `tree_${this.currentDir}_${entry.key}`)
              .virtualScroll({ totalCount: this.allDirectoryEntries.length })
          }
          .width('100%')
          .layoutWeight(1)
          .cachedCount(6)
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            bottom: this.store.keyboardHeightVp > 0
              ? OrbitTokens.SPACE_MD
              : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
          })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          .onWillScroll(
            (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
              if (
                (this.store.shellStore.isTextInputFocused || this.store.keyboardHeightVp > 0) &&
                isUserInitiatedScrollSource(scrollSource) &&
                Math.abs(scrollOffset) > 1
              ) {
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
}

/**
 * Recycled virtualized code line row (`@ComponentV2` + `@ObservedV2 OrbitCodeLineItem`).
 * Because `OrbitCodeLineItem.tokens` is `@Trace`, background on-demand page highlighting upgrades
 * visible rows in-place with zero `ListItem` teardown or scroll jump.
 */
@ReusableV2
@ComponentV2
struct OrbitCodeLineRow {
  @Param @Require item: OrbitCodeLineItem;
  @Param focused: boolean = false;
  @Param lineDigits: number = 4;
  @Param isDark: boolean = false;

  private tokenColor(tok: HighlightedTokenDto): ResourceColor {
    if (this.isDark) {
      return tok.fg_hex.length > 0 ? tok.fg_hex : ORBIT_COLOR.fgPrimary;
    }
    return (tok.light_fg_hex !== undefined && tok.light_fg_hex.length > 0)
      ? tok.light_fg_hex
      : ORBIT_COLOR.fgPrimary;
  }

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Text(this.item.lineNumber.toString().padStart(this.lineDigits, ' '))
        .attributeModifier(
          orbitTextMono(
            this.focused ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgSecondary,
            this.focused ? FontWeight.Medium : FontWeight.Normal
          )
        )
        .fontFeature('"tnum" 1')
        .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
        .maxLines(1)
        .constraintSize({ minWidth: this.lineDigits >= 6 ? 56 : (this.lineDigits >= 5 ? 48 : 38) })
        .flexShrink(0)
        .textAlign(TextAlign.End)
      Text() {
        ForEach(
          this.item.tokens,
          (tok: HighlightedTokenDto) => {
            Span(tok.text)
              .font(orbitSpanMonoFont(tok.bold ? FontWeight.Bold : FontWeight.Normal, tok.italic))
              .fontColor(this.tokenColor(tok))
          },
          (tok: HighlightedTokenDto, tIdx: number): string =>
            `${this.item.lineNumber}_${this.item.highlighted ? 1 : 0}_${this.isDark ? 1 : 0}_${tIdx}_${tok.text.length}`
        )
      }
      .fontFamily(OrbitTokens.FAMILY_MONO)
      .fontSize(OrbitTokens.FONT_META)
      .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .ellipsisMode(EllipsisMode.END)
      .copyOption(CopyOptions.LocalDevice)
      .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_MD, top: 1, bottom: 1 })
    .backgroundColor(this.focused ? ORBIT_COLOR.accentPrimarySoft : Color.Transparent)
    .alignItems(VerticalAlign.Top)
  }
}

/**
 * Scoped Read-Only File Viewer tab (`kind === 'file'` or in-place inside `Files`).
 * - Pure mobile preview: no edit/copy/wrap/rename/delete/reload/load-full toolbar clutter;
 *   every open (including same-file re-open via `openNonce`) fetches the latest file from host.
 * - Full-file `LazyForEach` virtualization (`OrbitVirtualCodeDataSource`) with on-demand
 *   viewport window syntax highlighting (160-line pages) and automatic >2 MiB tail streaming.
 */
@ComponentV2
export struct OrbitScopedFileViewerTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;
  @Param inPlaceBackMode: boolean = false;
  @Event onBackToFiles: () => void = () => {};

  @Local private fileView: WorkspaceFileViewDto | null = null;
  @Local private loadedTarget: OrbitFileTarget | null = null;
  @Local private resolvedReadTarget: OrbitFileTarget | null = null;
  @Local private loadErrorMessage: string = '';
  @Local private loading: boolean = false;
  @Local private totalLoadedLineCount: number = 0;
  @Local private codeMaxLineChars: number = 80;
  @Local private codeViewportWidthVp: number = 340;
  @Local private loadingChunk: boolean = false;
  @Local private chunkBinaryTailLocked: boolean = false;
  @Local private chunkSequenceLocked: boolean = false;
  @Local private loadedByteOffset: number = 0;
  @Local private activeFocusStartLine: number = 0;
  @Local private activeFocusEndLine: number = 0;

  private readonly codeDataSource: OrbitVirtualCodeDataSource = new OrbitVirtualCodeDataSource();
  private lastScopeKey: string = '';
  private lastTabId: string = '';
  private lastTarget: OrbitFileTarget | null = null;
  private lastOpenNonce: number = 0;
  private lastFocusLine: number | null = null;
  private lastFocusEndLine: number | null = null;
  private focusScrollTimerId: number = -1;
  private highlightTimerId: number = -1;
  private pendingHighlightPages: number[] = [];
  private etagAutoRetried: boolean = false;
  private loadSeq: number = 0;
  private disposed: boolean = false;
  private codeScroller: Scroller = new Scroller();
  private hCodeScroller: Scroller = new Scroller();
  private lastTargetHostConnected: boolean = false;
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  private isTargetHostConnected(): boolean {
    const targetHostId = this.tab.hostId.trim();
    if (targetHostId.length === 0) {
      return false;
    }
    const hosts = this.fleetStore.hosts;
    for (let i = 0; i < hosts.length; i++) {
      if (hosts[i].host_id === targetHostId) {
        return (
          hosts[i].connection_state === 'connected_direct' ||
          hosts[i].connection_state === 'connected_relay'
        );
      }
    }
    return false;
  }

  private effectiveScopeKey(): string {
    const clean = this.scopeKey.trim();
    return clean.length > 0 ? clean : this.store.sidePanelStore.activeScopeKey;
  }

  private currentTarget(): OrbitFileTarget {
    const hostId = this.tab.hostId.trim();
    const rawCwd = nonBlankPath(this.tab.cwd);
    const cwd = rawCwd.length > 0 ? rawCwd : '~';
    const path = nonBlankPath(this.tab.path);
    return {
      hostId: hostId,
      cwd: cwd,
      path: path
    };
  }

  private targetsEqual(a: OrbitFileTarget | null, b: OrbitFileTarget | null): boolean {
    if (a === null || b === null) {
      return false;
    }
    return isSameFileTarget(a.hostId, a.cwd, a.path, b.hostId, b.cwd, b.path);
  }

  private matchesCurrentTarget(target: OrbitFileTarget): boolean {
    return this.targetsEqual(target, this.currentTarget());
  }

  private navigateBackToFilesList(): void {
    dismissHarmonyKeyboard(this.getUIContext());
    if (this.inPlaceBackMode) {
      this.onBackToFiles();
      return;
    }
    const scope = this.effectiveScopeKey();
    const tabs = this.store.sidePanelStore.activeSnapshot.tabs;
    for (let i = 0; i < tabs.length; i++) {
      if (tabs[i].kind === 'files') {
        this.store.sidePanelStore.activate(tabs[i].tabId);
        return;
      }
    }
    const filesTab: OrbitSidePanelTab = {
      tabId: `files:${scope}`,
      kind: 'files',
      hostId: this.tab.hostId,
      agentId: this.tab.agentId,
      cwd: this.tab.cwd,
      path: null,
      parentHostId: this.tab.parentHostId,
      parentAgentId: this.tab.parentAgentId,
      title: 'Files',
      closable: true
    };
    this.store.sidePanelStore.openTabInScope(scope, filesTab, { source: 'user', activate: true });
  }

  private clearFocusScrollTimer(): void {
    if (this.focusScrollTimerId !== -1) {
      clearTimeout(this.focusScrollTimerId);
      this.focusScrollTimerId = -1;
    }
  }

  private clearHighlightTimer(): void {
    if (this.highlightTimerId !== -1) {
      clearTimeout(this.highlightTimerId);
      this.highlightTimerId = -1;
    }
    this.pendingHighlightPages = [];
  }

  private scheduleWindowHighlight(firstIdx: number, lastIdx: number, immediate: boolean = false): void {
    if (
      this.disposed ||
      this.fileView === null ||
      this.fileView.content_kind !== 'text' ||
      this.fileView.language.toLowerCase() === 'text' ||
      this.fileView.language.toLowerCase() === 'markdown' ||
      this.codeDataSource.totalCount() === 0
    ) {
      return;
    }
    const uncovered = this.codeDataSource.getUncoveredPages(
      firstIdx,
      lastIdx,
      ORBIT_CODE_HIGHLIGHT_PAGE_LINES
    );
    if (uncovered.length === 0) {
      return;
    }
    this.pendingHighlightPages = uncovered;
    if (this.highlightTimerId !== -1) {
      if (!immediate) {
        return;
      }
      clearTimeout(this.highlightTimerId);
      this.highlightTimerId = -1;
    }
    const expectedSeq = this.loadSeq;
    const delayMs = immediate ? 0 : 20;
    this.highlightTimerId = setTimeout(() => {
      this.highlightTimerId = -1;
      this.drainNextHighlightPage(expectedSeq);
    }, delayMs);
  }

  private highlightInFlightSeq: number = -1;

  private drainNextHighlightPage(expectedSeq: number): void {
    if (this.disposed || expectedSeq !== this.loadSeq || this.fileView === null) {
      this.pendingHighlightPages = [];
      if (this.highlightInFlightSeq === expectedSeq) {
        this.highlightInFlightSeq = -1;
      }
      return;
    }
    if (this.highlightInFlightSeq === expectedSeq) {
      return;
    }
    while (this.pendingHighlightPages.length > 0) {
      const pageIdx = this.pendingHighlightPages.shift()!;
      if (this.codeDataSource.isPageHighlighted(pageIdx)) {
        continue;
      }
      const slice = this.codeDataSource.buildPageCodeSlice(pageIdx, ORBIT_CODE_HIGHLIGHT_PAGE_LINES);
      if (slice.length === 0) {
        this.codeDataSource.markPageHighlighted(pageIdx);
        continue;
      }
      const lang = this.fileView.language;
      this.highlightInFlightSeq = expectedSeq;
      this.store.highlightScopedWorkspaceCodeAsync(
        lang,
        slice,
        ORBIT_CODE_HIGHLIGHT_PAGE_LINES
      ).then((hl: HighlightedCodeDto | null): void => {
        if (this.highlightInFlightSeq === expectedSeq) {
          this.highlightInFlightSeq = -1;
        }
        if (this.disposed || expectedSeq !== this.loadSeq) {
          return;
        }
        if (hl !== null && hl.lines.length > 0) {
          this.codeDataSource.applyHighlightedPage(pageIdx, hl.lines, ORBIT_CODE_HIGHLIGHT_PAGE_LINES);
        } else {
          this.codeDataSource.markPageHighlighted(pageIdx);
        }
        if (this.pendingHighlightPages.length > 0) {
          this.highlightTimerId = setTimeout((): void => {
            this.highlightTimerId = -1;
            this.drainNextHighlightPage(expectedSeq);
          }, 8);
        }
      }).catch((): void => {
        if (this.highlightInFlightSeq === expectedSeq) {
          this.highlightInFlightSeq = -1;
        }
        if (!this.disposed && expectedSeq === this.loadSeq) {
          this.codeDataSource.markPageHighlighted(pageIdx);
          if (this.pendingHighlightPages.length > 0) {
            this.highlightTimerId = setTimeout((): void => {
              this.highlightTimerId = -1;
              this.drainNextHighlightPage(expectedSeq);
            }, 8);
          }
        }
      });
      return;
    }
  }

  private syncFocusLineFromTab(): void {
    const startRaw = this.tab.focusLine !== undefined && this.tab.focusLine !== null ? Math.floor(this.tab.focusLine) : 0;
    const endRaw = this.tab.focusEndLine !== undefined && this.tab.focusEndLine !== null ? Math.floor(this.tab.focusEndLine) : 0;
    this.lastFocusLine = startRaw > 0 ? startRaw : null;
    this.lastFocusEndLine = endRaw >= startRaw && startRaw > 0 ? endRaw : null;
    this.activeFocusStartLine = startRaw > 0 ? startRaw : 0;
    this.activeFocusEndLine = startRaw > 0 ? Math.max(startRaw, endRaw) : 0;
  }

  private isFocusedCodeLine(lineNumber: number): boolean {
    if (this.activeFocusStartLine <= 0) {
      return false;
    }
    const endLine = this.activeFocusEndLine >= this.activeFocusStartLine
      ? this.activeFocusEndLine
      : this.activeFocusStartLine;
    return lineNumber >= this.activeFocusStartLine && lineNumber <= endLine;
  }

  private scheduleFocusLineScroll(): void {
    this.clearFocusScrollTimer();
    const targetLine = this.activeFocusStartLine;
    const total = this.codeDataSource.totalCount();
    if (targetLine <= 0 || total === 0) {
      return;
    }
    const clampedIndex = Math.max(0, Math.min(total - 1, targetLine - 1));
    // Highlight the landing window around `#L` immediately so jumped-to lines appear colored right away.
    this.scheduleWindowHighlight(clampedIndex - 40, clampedIndex + 80, true);
    const expectedSeq = this.loadSeq;
    this.focusScrollTimerId = setTimeout(() => {
      this.focusScrollTimerId = -1;
      if (this.disposed || expectedSeq !== this.loadSeq) {
        return;
      }
      try {
        this.codeScroller.scrollToIndex(clampedIndex, false, ScrollAlign.CENTER);
      } catch (_err) {
        // Ignore if List is not mounted yet.
      }
    }, 45);
  }

  private resetForTargetSwitch(): void {
    this.clearFocusScrollTimer();
    this.clearHighlightTimer();
    this.loadSeq += 1;
    this.fileView = null;
    this.loadedTarget = null;
    this.resolvedReadTarget = null;
    this.loadErrorMessage = '';
    this.loading = false;
    this.codeDataSource.clear();
    this.totalLoadedLineCount = 0;
    this.codeMaxLineChars = 80;
    this.loadingChunk = false;
    this.chunkBinaryTailLocked = false;
    this.chunkSequenceLocked = false;
    this.etagAutoRetried = false;
    this.loadedByteOffset = 0;
    this.syncFocusLineFromTab();
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastScopeKey = this.scopeKey;
    this.lastTabId = this.tab.tabId;
    this.lastTarget = this.currentTarget();
    this.lastOpenNonce = this.tab.openNonce ?? 0;
    this.lastTargetHostConnected = this.isTargetHostConnected();
    this.syncFocusLineFromTab();
    if (this.inPlaceBackMode) {
      this.store.registerFileViewerBackHandler((): boolean => {
        this.navigateBackToFilesList();
        return true;
      });
    } else {
      this.store.registerFileViewerBackHandler(null);
    }
    void this.loadFile();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.loadSeq += 1;
    this.clearFocusScrollTimer();
    this.clearHighlightTimer();
    this.store.registerFileViewerBackHandler(null);
  }

  @Monitor('tab', 'scopeKey')
  onTabChanged(_mon: IMonitor): void {
    const nextTarget = this.currentTarget();
    const nextOpenNonce = this.tab.openNonce ?? 0;
    const nextFocusLine = this.tab.focusLine !== undefined && this.tab.focusLine !== null && this.tab.focusLine > 0
      ? Math.floor(this.tab.focusLine)
      : null;
    const nextFocusEndLine =
      nextFocusLine !== null &&
      this.tab.focusEndLine !== undefined &&
      this.tab.focusEndLine !== null &&
      this.tab.focusEndLine >= nextFocusLine
        ? Math.floor(this.tab.focusEndLine)
        : null;
    if (
      this.scopeKey === this.lastScopeKey &&
      this.tab.tabId === this.lastTabId &&
      this.targetsEqual(this.lastTarget, nextTarget)
    ) {
      // Every explicit re-open (`openNonce` bump) reloads the latest file contents from host.
      if (nextOpenNonce > 0 && nextOpenNonce !== this.lastOpenNonce) {
        this.lastOpenNonce = nextOpenNonce;
        this.syncFocusLineFromTab();
        void this.loadFile();
        return;
      }
      if (nextFocusLine !== this.lastFocusLine || nextFocusEndLine !== this.lastFocusEndLine) {
        this.syncFocusLineFromTab();
        if (this.isTargetReady) {
          this.scheduleFocusLineScroll();
        }
      }
      return;
    }
    this.lastScopeKey = this.scopeKey;
    this.lastTabId = this.tab.tabId;
    this.lastTarget = nextTarget;
    this.lastOpenNonce = nextOpenNonce;
    this.lastTargetHostConnected = this.isTargetHostConnected();
    this.resetForTargetSwitch();
    void this.loadFile();
  }

  @Monitor('fleetStore.fleetRevision')
  onFleetRevisionChanged(_mon: IMonitor): void {
    const nowConnected = this.isTargetHostConnected();
    const becameConnected = nowConnected && !this.lastTargetHostConnected;
    this.lastTargetHostConnected = nowConnected;
    if (becameConnected && this.fileView === null && !this.loading && !this.disposed) {
      void this.loadFile();
    }
  }

  @Computed
  get isTargetReady(): boolean {
    return (
      !this.loading &&
      this.fileView !== null &&
      this.loadedTarget !== null &&
      this.matchesCurrentTarget(this.loadedTarget)
    );
  }

  private formatBytes(bytes: number): string {
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(1)} KB`;
    }
    return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  }

  private resolveHeaderMetaBase(view: WorkspaceFileViewDto): string {
    const sizeStr = this.formatBytes(view.size_bytes);
    if (view.content_kind === 'image') {
      const mime = (view.mime_type ?? '').trim().toLowerCase();
      let subtype = 'IMAGE';
      if (mime.indexOf('/') >= 0) {
        subtype = mime.substring(mime.indexOf('/') + 1).replace('+xml', '').toUpperCase();
      } else {
        const dot = view.path.lastIndexOf('.');
        if (dot >= 0 && dot + 1 < view.path.length) {
          subtype = view.path.substring(dot + 1).toUpperCase();
        }
      }
      return `${subtype} · ${sizeStr}`;
    }
    if (view.content_kind !== 'text') {
      const label = (view.mime_type ?? view.content_kind).toUpperCase();
      return `${label} · ${sizeStr}`;
    }
    return `${view.language} · ${sizeStr}`;
  }

  @Computed
  get codeLineDigits(): number {
    return this.totalLoadedLineCount >= 100000 ? 6 : (this.totalLoadedLineCount >= 10000 ? 5 : 4);
  }

  @Computed
  get imageDataUri(): string {
    const view = this.fileView;
    if (view === null || view.content_kind !== 'image' || view.truncated || view.content.length === 0) {
      return '';
    }
    const mime = (view.mime_type !== null && view.mime_type.trim().length > 0)
      ? view.mime_type.trim()
      : 'image/png';
    return `data:${mime};base64,${view.content}`;
  }

  private populateInitialCodeLines(view: WorkspaceFileViewDto): void {
    this.clearHighlightTimer();
    if (view.content_kind !== 'text' || view.content.length === 0) {
      this.codeDataSource.clear();
      this.totalLoadedLineCount = 0;
      this.codeMaxLineChars = 40;
      return;
    }
    if (view.language.toLowerCase() === 'markdown') {
      // Count lines cleanly for header metadata without populating the code List DataSource.
      let lineCount = 1;
      for (let i = 0; i < view.content.length; i++) {
        if (view.content.charCodeAt(i) === 10 && i < view.content.length - 1) {
          lineCount += 1;
        }
      }
      this.codeDataSource.clear();
      this.totalLoadedLineCount = lineCount;
      this.codeMaxLineChars = 40;
      return;
    }

    const sig = fileTargetRenderSig(this.loadedTarget);
    const total = this.codeDataSource.reset(
      sig,
      view.content,
      view.highlighted_lines,
      ORBIT_CODE_HIGHLIGHT_PAGE_LINES
    );
    this.totalLoadedLineCount = total;
    this.codeMaxLineChars = this.codeDataSource.maxLineChars;
    if (total > 0 && view.language.toLowerCase() !== 'text') {
      // Ensure initial visible viewport is highlighted immediately if daemon did not pre-highlight.
      this.scheduleWindowHighlight(0, ORBIT_CODE_HIGHLIGHT_PAGE_LINES - 1, true);
    }
  }

  private computedCodeContentWidthVp(): number {
    const scale = resolveActiveMonoFontScale(this.getUIContext());
    const gutterVp = (this.codeLineDigits * 8 + 14) * scale;
    const needed = Math.round(
      this.codeMaxLineChars * 8.0 * scale +
      gutterVp +
      OrbitTokens.SPACE_SM * 2 +
      OrbitTokens.SPACE_MD +
      24
    );
    return Math.max(this.codeViewportWidthVp, Math.min(MAX_CODE_CONTENT_WIDTH_VP, needed));
  }

  private get canLoadNextChunk(): boolean {
    if (
      this.fileView === null ||
      !this.fileView.truncated ||
      this.loadingChunk ||
      this.chunkBinaryTailLocked ||
      this.chunkSequenceLocked
    ) {
      return false;
    }
    const etag = (this.fileView.etag ?? '').trim();
    const maxChunkedCap = 16 * 1024 * 1024;
    return etag.length > 0 && this.loadedByteOffset > 0 && this.loadedByteOffset < maxChunkedCap &&
      this.loadedByteOffset < this.fileView.size_bytes;
  }

  private async loadFile(): Promise<void> {
    const target = this.currentTarget();
    this.clearFocusScrollTimer();
    this.clearHighlightTimer();
    this.loadSeq += 1;
    const seq = this.loadSeq;
    this.fileView = null;
    this.loadedTarget = null;
    this.resolvedReadTarget = null;
    this.loadErrorMessage = '';
    this.chunkBinaryTailLocked = false;
    this.chunkSequenceLocked = false;
    this.loadingChunk = false;
    this.loadedByteOffset = 0;

    if (target.hostId.length === 0 || target.cwd.length === 0 || target.path.length === 0) {
      this.loading = false;
      return;
    }

    this.loading = true;
    this.codeDataSource.clear();
    let outcome = await this.store.readScopedWorkspaceFileOutcome(target.hostId, target.cwd, target.path);
    let effectiveTarget: OrbitFileTarget = target;
    if (!outcome.ok) {
      const cross = this.store.resolveUniqueCrossHostFileTargetForPath(target.path, target.hostId);
      if (cross !== null) {
        const crossOutcome = await this.store.readScopedWorkspaceFileOutcome(
          cross.hostId,
          cross.cwd,
          cross.path
        );
        if (crossOutcome.ok && crossOutcome.data !== null) {
          outcome = crossOutcome;
          effectiveTarget = {
            hostId: cross.hostId,
            cwd: cross.cwd,
            path: cross.path
          };
        } else if (crossOutcome.errorDetail.length > 0) {
          outcome = crossOutcome;
        }
      }
    }
    if (!this.disposed && seq === this.loadSeq && this.matchesCurrentTarget(target)) {
      if (outcome.ok && outcome.data !== null) {
        const view = outcome.data;
        this.fileView = view;
        this.loadedTarget = target;
        this.resolvedReadTarget = effectiveTarget;
        this.loadErrorMessage = '';
        this.loadedByteOffset = view.next_offset_bytes !== undefined && view.next_offset_bytes > 0
          ? view.next_offset_bytes
          : view.content.length;
        this.populateInitialCodeLines(view);
        if (this.activeFocusStartLine > 0) {
          this.scheduleFocusLineScroll();
        }
      } else {
        this.fileView = null;
        this.loadedTarget = null;
        this.resolvedReadTarget = null;
        this.loadErrorMessage = outcome.errorDetail;
      }
      this.loading = false;
    }
  }

  private async loadNextFileChunk(): Promise<void> {
    if (!this.isTargetReady || !this.canLoadNextChunk || this.fileView === null) {
      return;
    }
    const tabTarget = this.currentTarget();
    const readTarget = this.resolvedReadTarget !== null ? this.resolvedReadTarget : tabTarget;
    const seq = this.loadSeq;
    const expectedEtag = (this.fileView.etag ?? '').trim();
    const offset = this.loadedByteOffset;
    this.loadingChunk = true;
    const res = await this.store.readScopedWorkspaceFileChunk({
      host_id: readTarget.hostId,
      cwd: readTarget.cwd,
      path: readTarget.path,
      offset_bytes: offset,
      max_bytes: 2 * 1024 * 1024,
      expected_etag: expectedEtag
    });
    if (this.disposed || seq !== this.loadSeq || !this.matchesCurrentTarget(tabTarget) || this.fileView === null) {
      return;
    }
    this.loadingChunk = false;
    if (!res.ok || res.data === null) {
      return;
    }
    const mergeRes = mergeWorkspaceFileChunk(
      this.fileView,
      offset,
      res.data,
      readTarget.hostId,
      readTarget.cwd,
      readTarget.path,
      expectedEtag
    );
    this.fileView = mergeRes.mergedView;
    this.loadedByteOffset = mergeRes.nextLoadedRawBytes;
    if (!mergeRes.ok) {
      if (mergeRes.etagMismatch && !this.etagAutoRetried) {
        this.etagAutoRetried = true;
        void this.loadFile();
      } else if (mergeRes.binaryTail) {
        this.chunkBinaryTailLocked = true;
      } else {
        this.chunkSequenceLocked = true;
      }
      return;
    }
    if (this.fileView.language.toLowerCase() !== 'markdown') {
      const prevCount = this.totalLoadedLineCount;
      const nextCount = this.codeDataSource.appendMergedContent(this.fileView.content);
      this.totalLoadedLineCount = nextCount;
      this.codeMaxLineChars = this.codeDataSource.maxLineChars;
      if (nextCount > prevCount) {
        this.scheduleWindowHighlight(Math.max(0, prevCount - 1), Math.min(nextCount - 1, prevCount + 80));
      }
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_XS }) {
      // Minimalist read-only file identity header (optional `<` only when drilled down from Files)
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.inPlaceBackMode) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.chevron_left'))
              .fontSize(16)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.iconPrimary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
              .accessibilityLevel('no')
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(ORBIT_COLOR.subtleSurface)
          .accessibilityText($r('app.string.files_back_to_list'))
          .onClick(() => {
            this.navigateBackToFilesList();
          })
        }

        Column({ space: 2 }) {
          Text(this.tab.path !== null && this.tab.path.length > 0 ? basenameOfPath(this.tab.path) : this.tab.title)
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.isTargetReady && this.fileView !== null) {
            if (this.fileView.content_kind === 'text' && this.totalLoadedLineCount > 0) {
              Text() {
                Span(`${this.resolveHeaderMetaBase(this.fileView)} · `)
                  .font(orbitSpanMonoFont())
                  .fontColor(ORBIT_COLOR.fgMuted)
                Span($r('app.string.code_block_line_count', this.totalLoadedLineCount))
                  .font(orbitSpanMonoFont())
                  .fontColor(ORBIT_COLOR.fgMuted)
              }
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            } else {
              Text(this.resolveHeaderMetaBase(this.fileView))
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          } else {
            Text(this.tab.path !== null ? middleEllipsizePath(this.tab.path, 48) : '')
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      // Relative directory path subtitle (only when header meta badge is shown so path is never duplicated)
      if (this.isTargetReady && this.fileView !== null && this.tab.path !== null && this.tab.path.indexOf('/') >= 0) {
        Text(middleEllipsizePath(this.tab.path, 52))
          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: OrbitTokens.SPACE_XS })
      }

      if (this.loading) {
        Column() {
          Blank()
          OrbitSpinner({
            spinnerSize: 18,
            tone: 'secondary'
          })
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else if (!this.isTargetReady || this.fileView === null) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Blank()
          Text($r('app.string.files_unavailable_scope'))
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
          if (this.loadErrorMessage.length > 0) {
            Text(this.loadErrorMessage)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .textAlign(TextAlign.Center)
              .maxLines(6)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .copyOption(CopyOptions.LocalDevice)
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          }
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else if (this.fileView.content_kind === 'image') {
        // Real inline image preview + tap to open pinch-to-zoom Lightbox (BUG-008)
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.imageDataUri.length > 0) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Image(this.imageDataUri)
                .objectFit(ImageFit.Contain)
                .width('100%')
                .layoutWeight(1)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .backgroundColor(ORBIT_COLOR.recessed)
                .accessibilityText($r('app.string.files_image_tap_lightbox'))
                .onClick(() => {
                  if (this.fileView !== null && this.imageDataUri.length > 0) {
                    this.store.openImageViewerModal(this.imageDataUri, basenameOfPath(this.fileView.path));
                  }
                })

              Text($r('app.string.files_image_tap_lightbox'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            }
            .width('100%')
            .layoutWeight(1)
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_MD,
              bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
            })
            .alignItems(HorizontalAlign.Center)
          } else {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Blank()
              SymbolGlyph($r('sys.symbol.picture'))
                .fontSize(32)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
                .accessibilityLevel('no')
              Text(`${basenameOfPath(this.fileView.path)} · ${this.formatBytes(this.fileView.size_bytes)}`)
                .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
                .fontFeature('"tnum" 1')
              Text($r('app.string.files_image_too_large'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              Blank()
            }
            .width('100%')
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Center)
          }
        }
        .width('100%')
        .layoutWeight(1)
      } else if (this.fileView.content_kind !== 'text') {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          OrbitIcon({
            icon: resolveSemanticFileSymbol(basenameOfPath(this.fileView.path)),
            iconSize: 28,
            iconColor: ORBIT_COLOR.fgMuted
          })
          Text(`${basenameOfPath(this.fileView.path)} · ${this.formatBytes(this.fileView.size_bytes)}`)
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            .fontFeature('"tnum" 1')
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else if (this.fileView.markdown_blocks.length > 0 && this.fileView.language.toLowerCase() === 'markdown') {
        Scroll() {
          Column() {
            RichMarkdownView({
              blocks: this.fileView.markdown_blocks,
              fallbackText: this.fileView.content,
              turnIndex: -1,
              hostId: this.resolvedReadTarget !== null ? this.resolvedReadTarget.hostId : this.tab.hostId,
              cwd: this.resolvedReadTarget !== null ? this.resolvedReadTarget.cwd : (this.tab.cwd ?? ''),
              baseFilePath: this.fileView.path,
              inSheet: this.compactSheetMode
            })
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
          })
          .alignItems(HorizontalAlign.Start)
        }
        .align(Alignment.TopStart)
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (
              (this.store.shellStore.isTextInputFocused || this.store.keyboardHeightVp > 0) &&
              isUserInitiatedScrollSource(scrollSource) &&
              Math.abs(yOffset) > 1
            ) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
        .onScrollEdge((side: Edge) => {
          if (side === Edge.Bottom && this.canLoadNextChunk) {
            void this.loadNextFileChunk();
          }
        })
      } else {
        // Full-file virtualized LazyForEach code viewer:
        // zero "Load Full" / "Load Next Chunk" chrome — viewport syntax highlighting and >2 MiB
        // tail streaming happen transparently as the user scrolls.
        // Outer Stack pins the vertical ScrollBar to the viewport right edge regardless of wide lines.
        Stack({ alignContent: Alignment.TopEnd }) {
          Scroll(this.hCodeScroller) {
            List({ space: 2, scroller: this.codeScroller }) {
              LazyForEach(
                this.codeDataSource,
                (lineItem: OrbitCodeLineItem) => {
                  ListItem() {
                    OrbitCodeLineRow({
                      item: lineItem,
                      focused: this.isFocusedCodeLine(lineItem.lineNumber),
                      lineDigits: this.codeLineDigits,
                      isDark: this.store.palette.isDark
                    })
                  }
                },
                (lineItem: OrbitCodeLineItem): string => lineItem.rowKey
              )

              if (this.loadingChunk) {
                ListItem() {
                  Row() {
                    OrbitSpinner({
                      spinnerSize: 14,
                      tone: 'secondary'
                    })
                  }
                  .width(this.codeViewportWidthVp)
                  .padding({ top: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
                  .justifyContent(FlexAlign.Center)
                }
              }
            }
            .width(this.computedCodeContentWidthVp())
            .height('100%')
            .cachedCount(16)
            .contentStartOffset(OrbitTokens.SPACE_SM)
            .contentEndOffset(Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp))
            .backgroundColor(ORBIT_COLOR.code)
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.None)
            .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
            .onWillScroll(
              (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
                if (
                  (this.store.shellStore.isTextInputFocused || this.store.keyboardHeightVp > 0) &&
                  isUserInitiatedScrollSource(scrollSource) &&
                  Math.abs(scrollOffset) > 1
                ) {
                  dismissHarmonyKeyboard(this.getUIContext());
                }
              }
            )
            .onScrollIndex((first: number, last: number) => {
              this.codeDataSource.pruneDistantItemCache(first, last, 320);
              this.scheduleWindowHighlight(first - 40, last + 80);
              if (this.canLoadNextChunk && last >= this.totalLoadedLineCount - 80) {
                void this.loadNextFileChunk();
              }
            })
          }
          .align(Alignment.TopStart)
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Auto)
          .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(16) })
          .width('100%')
          .height('100%')
          .backgroundColor(ORBIT_COLOR.code)
          .onTouch((event: TouchEvent): void => {
            handleOrbitHorizontalScrollTouch(event, this.hCodeScroller, this.compactSheetMode);
          })
          .onWillScroll(
            (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
              return handleOrbitHorizontalWillScroll(
                xOffset,
                scrollState,
                scrollSource,
                this.hCodeScroller,
                false,
                this.compactSheetMode
              );
            }
          )
          .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
            handleOrbitHorizontalDidScroll(xOffset, scrollState, this.compactSheetMode);
          })
          .onAreaChange((_oldArea: Area, newArea: Area): void => {
            const w = Number(newArea.width);
            if (Number.isFinite(w) && w > 120 && Math.abs(w - this.codeViewportWidthVp) >= 4) {
              this.codeViewportWidthVp = w;
            }
          })

          OrbitInsetScrollBar({
            scroller: this.codeScroller,
            state: BarState.Auto,
            topInsetVp: OrbitTokens.SPACE_SM,
            bottomInsetVp: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
          })
            .position({ end: LengthMetrics.vp(0), top: LengthMetrics.vp(0) })
            .zIndex(2)
        }
        .width('100%')
        .layoutWeight(1)
        .backgroundColor(ORBIT_COLOR.code)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
