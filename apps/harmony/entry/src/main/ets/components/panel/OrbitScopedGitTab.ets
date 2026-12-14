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
  orbitCompactMenu,
  orbitInputMono,
  orbitInputSubhead,
  orbitMenuCustomItem,
  orbitNativeMenuOptions,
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
  OrbitMenuActionParams,
  OrbitMenuActionRow,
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
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { RichMarkdownView } from '../stage/RichMarkdownView';
import { isDirectImagePreviewPath } from '../stage/StageLinkLogic';

import { resolveActiveMonoFontScale } from './OrbitScopedFileViewerTab';

const INITIAL_DIFF_LINE_CAP: number = 120;
const MAX_DIFF_CONTENT_WIDTH_VP: number = 4400;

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
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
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

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: this.currentTargetKey(),
        focusCooldownMs: 10_000,
        pollIntervalMs: 30_000,
        maxPollTicks: 10,
        shouldSkip: (): boolean =>
          this.disposed || this.writeBusy || this.showCommitPanel || this.showPrPanel || this.showPushPanel,
        onRevalidate: async (): Promise<void> => {
          this.reloadScopedGit(true, false, true);
          await this.refreshCollabStatus();
        }
      });
    }
    return this.autoRevalidate;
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
    const ctrl = this.ensureAutoRevalidate();
    ctrl.markFresh();
    ctrl.setVisible(true);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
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
    let ok = false;
    try {
      ok = await fn(host, cwd);
    } finally {
      if (!this.disposed && tv === this.targetVersion && wSeq === this.writeSeq && targetKey === this.currentTargetKey()) {
        this.writeBusy = false;
      }
    }
    // Use targetVersion + writeSeq (isolated from collabSeq) so concurrent manual refresh never strands writeBusy (P1-8).
    if (this.disposed || tv !== this.targetVersion || wSeq !== this.writeSeq || targetKey !== this.currentTargetKey()) {
      return false;
    }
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
  private renderGitFileMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      symbol: params.symbol,
      symbolWeight: params.symbolWeight,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? OrbitTokens.MENU_SYMBOL_SIZE
    })
  }

  @Builder
  private renderDiffFileOverflowMenu(filePath: string): void {
    Menu() {
      MenuItemGroup() {
        MenuItem((): void => {
          this.renderGitFileMenuAction({
            symbol: $r('sys.symbol.trash'),
            iconColor: ORBIT_COLOR.statusDanger,
            label: $r('app.string.git_discard'),
            labelColor: ORBIT_COLOR.statusDanger
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .enabled(!this.writeBusy)
          .onClick((): void => {
            const targetPath = this.resolveRowActionPath(filePath);
            this.openDiscardConfirmForFile(targetPath);
          })
      }
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_COMPACT))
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

                  if (!this.stagedMode) {
                    Button({ type: ButtonType.Circle, stateEffect: true }) {
                      SymbolGlyph($r('sys.symbol.dot_grid_2x2'))
                        .fontSize(15)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.iconSecondary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .accessibilityLevel('no')
                    }
                    .width(OrbitTokens.CONTROL_PILL_MD)
                    .height(OrbitTokens.CONTROL_PILL_MD)
                    .responseRegion({
                      x: -4,
                      y: -4,
                      width: OrbitTokens.HIT_COMPACT,
                      height: OrbitTokens.HIT_COMPACT
                    })
                    .padding(0)
                    .backgroundColor(ORBIT_COLOR.subtleSurface)
                    .flexShrink(0)
                    .enabled(!this.writeBusy)
                    .accessibilityText($r('app.string.git_file_more_actions_a11y'))
                    .bindMenu(
                      this.renderDiffFileOverflowMenu(ri.item.filePath),
                      orbitNativeMenuOptions(Placement.BottomRight)
                    )
                  }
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
          bottom: 0
        })
        .contentEndOffset(
          this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        )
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

      Column() {
        this.renderGitBodyState()
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}

