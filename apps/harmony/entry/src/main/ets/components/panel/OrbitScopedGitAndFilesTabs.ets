import {
  DiffFileDto,
  DiffLineDto,
  FlatDiffRowDto,
  GitCreatePrResultDto,
  GitReviewDto,
  GitStashEntryDto,
  HighlightedCodeDto,
  HighlightedLineDto,
  HighlightedTokenDto,
  WorkspaceFileViewDto,
  basenameOfPath,
  isAutoCollapsedDiffPath,
  isWorkspaceFileEditable,
  matchesGitDiscardConfirmation,
  mergeWorkspaceFileChunk,
  nonBlankPath,
  resolveGitDiffRowActionPath
} from '../../model/OrbitTypes';
import {
  OrbitGitDiffModeState,
  OrbitHarmonyStore,
  OrbitScopedGitCollabData,
  OrbitWorkspaceFileWriteOutcome
} from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  OrbitSidePanelTab,
  canonicalFileTabId,
  encodeSidePanelKeyTuple,
  isSameFileTarget
} from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitSearchIcons,
  orbitSpanMonoFont,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitDisclosureChevron, OrbitIcon, OrbitSpinner, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';
import { OrbitPullRefreshController } from '../settings/OrbitSettingsNavModel';
import { RichMarkdownView } from '../stage/RichMarkdownView';

const INITIAL_DIFF_LINE_CAP: number = 120;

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

  private lastTargetKey: string = '';
  private lastBoundHostId: string = '';
  private lastBoundCwd: string | null = null;
  private lastBoundPath: string | null = null;
  private targetVersion: number = 0;
  @Local private isRefreshing: boolean = false;
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  private collabSeq: number = 0;
  private writeSeq: number = 0;
  private commitDraftVersion: number = 0;
  private prDraftVersion: number = 0;
  private disposed: boolean = false;
  @Local private store: OrbitHarmonyStore = orbitRuntime();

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
      this.reloadScopedGit(true, true);
      void this.refreshCollabStatus();
      return;
    }
    const desiredStaged = this.tab.gitStaged === true;
    if (this.tab.gitStaged !== undefined && desiredStaged !== this.stagedMode) {
      this.stagedMode = desiredStaged;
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
        fontColor: this.store.palette.accentPrimary,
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

  private formatLineGutter(ln: DiffLineDto): string {
    if (ln.kind === 'hunk_header' || ln.kind === 'meta') {
      return '';
    }
    const oldStr = ln.old_line !== null ? ln.old_line.toString().padStart(3, ' ') : '   ';
    const newStr = ln.new_line !== null ? ln.new_line.toString().padStart(3, ' ') : '   ';
    return `${oldStr} ${newStr} `;
  }

  @Builder
  private renderScopedDiffList() {
    List({ space: 0 }) {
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
                  iconColor: this.store.palette.fgMuted
                })

                Text(ri.item.filePath)
                  .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Bold))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)

                if (ri.item.additions > 0) {
                  Text(`+${ri.item.additions}`)
                    .attributeModifier(orbitTextMeta(this.store.palette.statusDirect, FontWeight.Bold))
                }
                if (ri.item.deletions > 0) {
                  Text(`-${ri.item.deletions}`)
                    .attributeModifier(orbitTextMeta(this.store.palette.statusDanger, FontWeight.Bold))
                }
              }
              .layoutWeight(1)
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .alignItems(VerticalAlign.Center)
              .onClick(() => {
                dismissHarmonyKeyboard(this.getUIContext());
                this.toggleFileCollapsed(ri.item.filePath);
              })

              if (!this.stagedMode) {
                Button($r('app.string.git_discard'), { type: ButtonType.Capsule, stateEffect: true })
                  .attributeModifier(
                    orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft)
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: 10, right: 10 })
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
                  orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: 10, right: 10 })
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
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 4, bottom: 4 })
            .margin({ top: OrbitTokens.SPACE_XS })
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .alignItems(VerticalAlign.Center)
          }
        })
        .template('show_more', (ri: RepeatItem<FlatDiffRowDto>) => {
          ListItem() {
            Button({ type: ButtonType.Normal, stateEffect: true }) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                Text($r('app.string.git_show_all_lines', ri.item.totalLineCount))
                  .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Medium))
                Text(`(+${ri.item.hiddenLineCount})`)
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              }
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .backgroundColor(this.store.palette.subtleSurface)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .margin({ top: 2, bottom: OrbitTokens.SPACE_XS })
            .onClick(() => {
              this.expandAllLinesForFile(ri.item.filePath);
            })
          }
        })
        .template('diff_line', (ri: RepeatItem<FlatDiffRowDto>) => {
          ListItem() {
            if (ri.item.line !== null) {
              Row() {
                Text() {
                  Span(this.formatLineGutter(ri.item.line))
                    .font(orbitSpanMonoFont())
                    .fontColor(this.store.palette.fgMuted)
                  Span(
                    ri.item.line.kind === 'added'
                      ? '+ '
                      : (ri.item.line.kind === 'removed'
                        ? '- '
                        : (ri.item.line.kind === 'hunk_header' || ri.item.line.kind === 'meta' ? '' : '  '))
                  )
                    .font(orbitSpanMonoFont(FontWeight.Bold))
                    .fontColor(
                      ri.item.line.kind === 'added'
                        ? this.store.palette.statusDirect
                        : (ri.item.line.kind === 'removed' ? this.store.palette.statusDanger : this.store.palette.fgMuted)
                    )
                  Span(ri.item.line.content)
                    .font(orbitSpanMonoFont())
                    .fontColor(
                      ri.item.line.kind === 'added'
                        ? this.store.palette.statusDirect
                        : (ri.item.line.kind === 'removed'
                          ? this.store.palette.statusDanger
                          : (ri.item.line.kind === 'hunk_header' || ri.item.line.kind === 'meta'
                            ? this.store.palette.accentPrimary
                            : this.store.palette.fgPrimary))
                    )
                }
                .copyOption(CopyOptions.LocalDevice)
                .width('100%')
              }
              .width('100%')
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 2, bottom: 2 })
              .backgroundColor(
                ri.item.line.kind === 'added'
                  ? this.store.palette.diffAddedBg
                  : (ri.item.line.kind === 'removed' ? this.store.palette.diffRemovedBg : this.store.palette.code)
              )
              .onClick(() => {
                const ln = ri.item.line;
                if (ln !== null && ln.kind !== 'meta' && ln.kind !== 'hunk_header') {
                  this.store.quoteDiffLineIntoComposer(this.resolveRowActionPath(ri.item.filePath), ln);
                }
              })
            }
          }
        })
        .each((_ri: RepeatItem<FlatDiffRowDto>) => {
          ListItem() {}
        })
        .virtualScroll({ totalCount: this.flatDiffRows.length })
    }
    .width('100%')
    .height('100%')
    .cachedCount(8)
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
    })
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
    .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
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
          .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        Blank()
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    } else if (this.diffModeState === 'unverified' && this.flatDiffRows.length === 0) {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Blank()
        OrbitIcon({
          icon: $r('app.media.ic_lucide_triangle_alert'),
          iconSize: 24,
          iconColor: this.store.palette.statusWarning
        })
        Text(
          this.stagedMode
            ? $r('app.string.git_staged_unverified')
            : $r('app.string.git_unstaged_unverified')
        )
          .attributeModifier(orbitTextBody(this.store.palette.fgPrimary))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .textAlign(TextAlign.Center)
        Text($r('app.string.git_diff_unconfirmed_notice'))
          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .textAlign(TextAlign.Center)
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        Button($r('app.string.git_refresh_diff'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
          )
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: 16, right: 16 })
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
        OrbitIcon({
          icon: $r('app.media.ic_lucide_circle_check'),
          iconSize: 26,
          iconColor: this.store.palette.fgMuted
        })
        Text($r('app.string.git_working_tree_clean_scope'))
          .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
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
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(
            this.stagedMode
              ? $r('app.string.git_header_staged_count', this.diffFiles.length)
              : $r('app.string.git_header_unstaged_count', this.diffFiles.length)
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button(
          this.stagedMode ? $r('app.string.git_mode_staged') : $r('app.string.git_mode_unstaged'),
          { type: ButtonType.Capsule, stateEffect: true }
        )
          .attributeModifier(
            orbitButtonMeta(
              this.stagedMode ? this.store.palette.onAccent : this.store.palette.fgPrimary,
              this.stagedMode ? this.store.palette.accentPrimaryFill : this.store.palette.subtleSurface
            )
          )
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .onClick(() => {
            this.stagedMode = !this.stagedMode;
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
            .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
            .onClick(() => {
              this.toggleCollapseExpandAll();
            })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 16,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.git_refresh_review_aria'))
        .onClick(() => {
          this.reloadScopedGit(true);
          void this.refreshCollabStatus();
        })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      // Action strip: Stage/Unstage All, Commit, Push, PR, Stash Save, Stash Pop (with fade mask; BUG-024)
      Stack({ alignContent: Alignment.End }) {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            Button(
              this.stagedMode ? $r('app.string.git_unstage_all') : $r('app.string.git_stage_all'),
              { type: ButtonType.Capsule, stateEffect: true }
            )
              .attributeModifier(
                orbitButtonMeta(
                  this.totalWorkingTreeChangeCount > 0 ? this.store.palette.fgPrimary : this.store.palette.fgMuted,
                  this.store.palette.listCard
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
                  this.showCommitPanel ? this.store.palette.onAccent : this.store.palette.fgPrimary,
                  this.showCommitPanel ? this.store.palette.accentPrimaryFill : this.store.palette.listCard
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
                  this.showPushPanel ? this.store.palette.onAccent : this.store.palette.fgPrimary,
                  this.showPushPanel ? this.store.palette.accentPrimaryFill : this.store.palette.listCard
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
                  this.showPrPanel ? this.store.palette.onAccent : this.store.palette.fgPrimary,
                  this.showPrPanel ? this.store.palette.accentPrimaryFill : this.store.palette.listCard
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
                  this.totalWorkingTreeChangeCount > 0 ? this.store.palette.fgSecondary : this.store.palette.fgMuted,
                  this.store.palette.listCard
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
                    this.showStashListPanel ? this.store.palette.onAccent : this.store.palette.accentPrimary,
                    this.showStashListPanel
                      ? this.store.palette.accentPrimaryFill
                      : this.store.palette.accentPrimarySoft
                  )
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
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
        .width('100%')

        Row()
          .width(20)
          .height(OrbitTokens.HIT_COMPACT)
          .hitTestBehavior(HitTestMode.None)
          .linearGradient({
            direction: GradientDirection.Left,
            colors: [
              [this.store.palette.canvas, 0.0],
              [$r('app.color.orbit_surface_base_transparent'), 1.0]
            ]
          })
      }
      .width('100%')

      // Conflicts / Rebase Alert Strip
      if (
        this.collabData.conflicts.length > 0 ||
        (this.collabData.rebaseStatus !== null && this.collabData.rebaseStatus.in_progress)
      ) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_triangle_alert'),
              iconSize: 14,
              iconColor: this.store.palette.statusDanger
            })
            Text(
              this.collabData.conflicts.length > 0
                ? `${this.collabData.conflicts.length} merge conflict(s)`
                : 'Rebase in progress'
            )
              .attributeModifier(orbitTextMeta(this.store.palette.statusDanger, FontWeight.Bold))
              .layoutWeight(1)
          }
          .width('100%')

          Row({ space: OrbitTokens.SPACE_XS }) {
            Button($r('app.string.git_rebase_continue'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .height(30)
              .padding({ left: 10, right: 10 })
              .enabled(!this.writeBusy)
              .onClick(() => {
                void this.runScopedWrite((h: string, c: string): Promise<boolean> =>
                  this.store.gitRebaseContinueScoped(h, c)
                );
              })
            Button($r('app.string.git_rebase_abort'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.listCard))
              .height(OrbitTokens.CONTROL_PILL_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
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
        .backgroundColor(this.store.palette.statusDangerSoft)
        .borderRadius(OrbitTokens.RADIUS_MD)
      }

      // Two-Step Destructive Discard Confirmation Dialog (requires exact filename input)
      if (this.discardTargetPath.length > 0) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.git_discard_title'))
            .attributeModifier(orbitTextSubhead(this.store.palette.statusDanger, FontWeight.Bold))
            .width('100%')
          Text($r('app.string.git_discard_warning', this.discardTargetPath))
            .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary))
            .width('100%')

          TextInput({
            placeholder: $r('app.string.git_discard_input_placeholder'),
            text: this.discardConfirmInput
          })
            .attributeModifier(
              orbitInputMono(
                this.store.palette.fgPrimary,
                this.store.palette.fgMuted,
                this.store.palette.recessed
              )
            )
            .height(36)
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

          Row({ space: OrbitTokens.SPACE_XS }) {
            Toggle({ type: ToggleType.Switch, isOn: this.discardIncludeUntracked })
              .selectedColor(this.store.palette.statusDanger)
              .onChange((on: boolean) => {
                this.discardIncludeUntracked = on;
              })
            Text($r('app.string.git_discard_include_untracked'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              .layoutWeight(1)

            Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
              .height(30)
              .padding({ left: 10, right: 10 })
              .onClick(() => {
                this.discardTargetPath = '';
                this.discardConfirmInput = '';
              })

            Button($r('app.string.git_discard_confirm_action'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.statusDanger))
              .height(30)
              .padding({ left: 10, right: 10 })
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
          .alignItems(VerticalAlign.Center)
        }
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .backgroundColor(this.store.palette.statusDangerSoft)
        .borderRadius(OrbitTokens.RADIUS_MD)
      }

      // Collapsible Push Panel
      if (this.showPushPanel) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            TextInput({
              placeholder: $r('app.string.git_push_remote_placeholder'),
              text: this.pushRemoteInput
            })
              .attributeModifier(
                orbitInputMono(
                  this.store.palette.fgPrimary,
                  this.store.palette.fgMuted,
                  this.store.palette.recessed
                )
              )
              .height(36)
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
                  this.store.palette.fgPrimary,
                  this.store.palette.fgMuted,
                  this.store.palette.recessed
                )
              )
              .height(36)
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

          Row({ space: OrbitTokens.SPACE_XS }) {
            Toggle({ type: ToggleType.Switch, isOn: this.pushSetUpstream })
              .selectedColor(this.store.palette.accentPrimaryFill)
              .onChange((on: boolean) => {
                this.pushSetUpstream = on;
              })
            Text($r('app.string.git_push_set_upstream'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              .layoutWeight(1)

            Button($r('app.string.git_push'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .height(30)
              .padding({ left: 12, right: 12 })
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
          .alignItems(VerticalAlign.Center)
        }
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      }

      // Collapsible Stash List Panel
      if (this.showStashListPanel && this.collabData.stashes.length > 0) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.git_stash_list_title'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Bold))
            .width('100%')
          ForEach(
            this.collabData.stashes,
            (entry: GitStashEntryDto) => {
              Row({ space: OrbitTokens.SPACE_XS }) {
                Column({ space: 2 }) {
                  Text(entry.stash_ref)
                    .attributeModifier(orbitTextMono(this.store.palette.accentPrimary, FontWeight.Bold))
                    .maxLines(1)
                  Text(entry.message)
                    .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Button($r('app.string.git_stash_pop'), { type: ButtonType.Capsule, stateEffect: true })
                  .attributeModifier(
                    orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft)
                  )
                  .height(28)
                  .padding({ left: 10, right: 10 })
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
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      }

      // Collapsible Commit Panel
      if (this.showCommitPanel) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          TextArea({
            placeholder: $r('app.string.git_commit_placeholder'),
            text: this.commitMessageInput
          })
            .fontSize(OrbitTokens.FONT_META)
            .fontColor(this.store.palette.fgPrimary)
            .placeholderColor(this.store.palette.fgMuted)
            .backgroundColor(this.store.palette.recessed)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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

          Row({ space: OrbitTokens.SPACE_XS }) {
            Toggle({ type: ToggleType.Switch, isOn: this.commitAmend })
              .selectedColor(this.store.palette.accentPrimaryFill)
              .onChange((on: boolean) => {
                this.commitAmend = on;
                this.commitDraftVersion += 1;
              })
            Text($r('app.string.git_amend'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              .layoutWeight(1)

            Button($r('app.string.git_generate_message'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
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
              .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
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
          .alignItems(VerticalAlign.Center)
        }
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      }

      // Collapsible PR Panel
      if (this.showPrPanel) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          if (
            this.collabData.prStatus !== null &&
            this.collabData.prStatus.number !== undefined &&
            this.collabData.prStatus.number !== null
          ) {
            Row({ space: OrbitTokens.SPACE_XS }) {
              Text(`#${this.collabData.prStatus.number} ${this.collabData.prStatus.title ?? ''}`)
                .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Bold))
                .maxLines(2)
                .layoutWeight(1)
              Text((this.collabData.prStatus.state ?? 'OPEN').toUpperCase())
                .attributeModifier(orbitTextMeta(this.store.palette.statusDirect, FontWeight.Medium))
                .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                .backgroundColor(this.store.palette.statusDirectSoft)
                .borderRadius(999)
            }
            .width('100%')

            if ((this.collabData.prStatus.url ?? '').length > 0) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                Text(
                  `${this.collabData.prStatus.passing_checks ?? 0} passing · ${this.collabData.prStatus.failing_checks ?? 0} failing`
                )
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                  .layoutWeight(1)
                Button($r('app.string.action_copy'), { type: ButtonType.Capsule, stateEffect: true })
                  .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
                  .height(28)
                  .padding({ left: 10, right: 10 })
                  .onClick(() => {
                    this.store.copyToClipboard(this.collabData.prStatus?.url ?? '', 'Copied PR URL');
                  })
              }
              .width('100%')
            }
          } else {
            TextInput({
              placeholder: $r('app.string.git_pr_title_placeholder'),
              text: this.prTitleInput
            })
              .attributeModifier(
                orbitInputSubhead(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .height(36)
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
              .fontColor(this.store.palette.fgPrimary)
              .placeholderColor(this.store.palette.fgMuted)
              .backgroundColor(this.store.palette.recessed)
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

            Row({ space: OrbitTokens.SPACE_XS }) {
              Toggle({ type: ToggleType.Switch, isOn: this.prDraft })
                .selectedColor(this.store.palette.accentPrimaryFill)
                .onChange((on: boolean) => {
                  this.prDraft = on;
                  this.prDraftVersion += 1;
                })
              Text($r('app.string.git_pr_draft'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                .layoutWeight(1)
              Button($r('app.string.git_create_pr'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
                .height(30)
                .padding({ left: 12, right: 12 })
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
            .alignItems(VerticalAlign.Center)
          }
        }
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      }

      Row() {
        Search({ value: this.filterQuery, placeholder: $r('app.string.git_filter_changed_placeholder') })
          .attributeModifier(orbitSearchIcons(this.store.palette))
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .backgroundColor(this.store.palette.recessed)
          .fontColor(this.store.palette.fgPrimary)
          .placeholderColor(this.store.palette.fgMuted)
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
    .backgroundColor(this.store.palette.canvas)
  }
}

interface OrbitFileTreeEntry {
  key: string;
  name: string;
  fullPath: string;
  isDir: boolean;
  childFileCount: number;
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

function isHiddenOrNoiseFilePath(relPath: string): boolean {
  const parts = relPath.split('/');
  for (let i = 0; i < parts.length; i++) {
    const seg = parts[i];
    if (seg.length === 0) {
      continue;
    }
    if (HIDDEN_NOISE_DIRS.indexOf(seg) >= 0) {
      return true;
    }
    // Hide dot-directories (e.g. `.sqlx/...`, `.github/...`) by default, while keeping
    // root dotfiles like `.gitignore` or `.dockerignore` visible when browsing root.
    if (i < parts.length - 1 && seg.startsWith('.')) {
      return true;
    }
    if (seg === '.DS_Store') {
      return true;
    }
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
        childFileCount: 0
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
      childFileCount: count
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

  @Local private files: string[] = [];
  @Local private query: string = '';
  @Local private currentDir: string = '';
  @Local private showHiddenFiles: boolean = false;
  @Local private visibleLimit: number = 250;
  @Local private activePreviewPath: string = '';
  @Local private showCreateForm: boolean = false;
  @Local private createPathInput: string = '';
  @Local private createAsDir: boolean = false;
  @Local private busy: boolean = false;

  private lastTargetKey: string = '';
  private loadSeq: number = 0;
  private disposed: boolean = false;
  private listScroller: Scroller = new Scroller();
  @Local private store: OrbitHarmonyStore = orbitRuntime();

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
    const key = this.lastTargetKey;
    this.query = this.store.getFilesSearchQuery(key);
    this.currentDir = this.store.getFilesCurrentDir(key);
    this.reloadFiles(true);
    this.registerDirBackHandler();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.loadSeq += 1;
    this.store.registerFileViewerBackHandler(null);
  }

  @Monitor('tab', 'scopeKey', 'store.gitPanelRevision', 'store.panelDataRevision')
  onTabChanged(_mon: IMonitor): void {
    const nextKey = this.currentTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.lastTargetKey = nextKey;
      this.loadSeq += 1;
      this.files = [];
      this.query = this.store.getFilesSearchQuery(nextKey);
      this.currentDir = this.store.getFilesCurrentDir(nextKey);
      this.activePreviewPath = '';
      this.visibleLimit = 250;
      this.showCreateForm = false;
      this.createPathInput = '';
      this.createAsDir = false;
      this.busy = false;
      this.reloadFiles(true);
      this.registerDirBackHandler();
      return;
    }
    this.reloadFiles(false);
  }

  private updateQuery(val: string): void {
    this.query = val;
    this.visibleLimit = 250;
    this.store.setFilesSearchQuery(this.currentTargetKey(), val);
  }

  private navigateToDirectory(dir: string): void {
    this.currentDir = dir;
    this.visibleLimit = 250;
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

  private async handleCreateEntry(): Promise<void> {
    const host = this.tab.hostId.trim();
    const cwd = nonBlankPath(this.tab.cwd);
    // Preserve exact user path (only reject whitespace-only input; Codex #5).
    const rawPath = this.createPathInput;
    if (host.length === 0 || cwd.length === 0 || rawPath.trim().length === 0 || this.busy) {
      return;
    }
    const resolvedRelPath =
      this.currentDir.length > 0 && rawPath.indexOf('/') < 0 && !rawPath.startsWith(this.currentDir + '/')
        ? `${this.currentDir}/${rawPath}`
        : rawPath;
    const targetKey = this.currentTargetKey();
    const seq = this.loadSeq;
    const isDir = this.createAsDir;
    dismissHarmonyKeyboard(this.getUIContext());
    this.busy = true;
    const ok = await this.store.createScopedWorkspaceEntry(
      host,
      cwd,
      resolvedRelPath,
      isDir,
      isDir ? null : ''
    );
    if (this.disposed || seq !== this.loadSeq || targetKey !== this.currentTargetKey()) {
      return;
    }
    this.busy = false;
    if (ok) {
      this.createPathInput = '';
      this.createAsDir = false;
      this.showCreateForm = false;
      this.reloadFiles(true);
      if (!isDir) {
        this.activePreviewPath = resolvedRelPath;
      }
    }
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
  get allSearchMatches(): string[] {
    const q = this.query.trim().toLowerCase();
    if (q.length === 0) {
      return [];
    }
    const includeHidden = this.showHiddenFiles || q.startsWith('.');
    const out: string[] = [];
    for (let i = 0; i < this.files.length; i++) {
      const p = this.files[i];
      if (!includeHidden && isHiddenOrNoiseFilePath(p)) {
        continue;
      }
      if (p.toLowerCase().indexOf(q) >= 0) {
        out.push(p);
      }
    }
    return out;
  }

  @Computed
  get visibleSearchMatches(): string[] {
    const all = this.allSearchMatches;
    return all.length <= this.visibleLimit ? all : all.slice(0, this.visibleLimit);
  }

  @Computed
  get allDirectoryEntries(): OrbitFileTreeEntry[] {
    return buildDirectoryTreeEntries(this.files, this.currentDir, this.showHiddenFiles);
  }

  @Computed
  get visibleDirectoryEntries(): OrbitFileTreeEntry[] {
    const all = this.allDirectoryEntries;
    return all.length <= this.visibleLimit ? all : all.slice(0, this.visibleLimit);
  }

  private buildInPlacePreviewTab(): OrbitSidePanelTab {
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
          tab: this.buildInPlacePreviewTab(),
          scopeKey: this.scopeKey,
          inPlaceBackMode: true,
          onBackToFiles: () => {
            this.activePreviewPath = '';
            this.registerDirBackHandler();
          },
          onFileDeleted: () => {
            this.activePreviewPath = '';
            this.reloadFiles(true);
            this.registerDirBackHandler();
          },
          onFileRenamed: (nextPath: string) => {
            this.activePreviewPath = nextPath;
            this.reloadFiles(true);
          }
        })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.store.palette.canvas)
    } else {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Column({ space: 2 }) {
            Text($r('app.string.files_panel_title'))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
              .maxLines(1)
            Text(
              this.tab.cwd !== null && this.tab.cwd.length > 0
                ? $r(
                  'app.string.files_header_summary',
                  basenameOfPath(this.tab.cwd),
                  this.files.length - (this.showHiddenFiles ? 0 : this.hiddenFileCount)
                )
                : $r('app.string.files_no_directory')
            )
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Button($r('app.string.files_new_entry'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(
                this.showCreateForm ? this.store.palette.fgPrimary : this.store.palette.onAccent,
                this.showCreateForm ? this.store.palette.subtleSurface : this.store.palette.accentPrimaryFill
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .enabled(this.tab.hostId.length > 0 && (this.tab.cwd ?? '').length > 0)
            .onClick(() => {
              this.showCreateForm = !this.showCreateForm;
            })

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_refresh_cw'),
              iconSize: 16,
              iconColor: this.store.palette.iconPrimary
            })
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText($r('app.string.files_refresh_list_aria'))
          .onClick(() => {
            this.reloadFiles(true);
          })
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)

        if (this.showCreateForm) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            TextInput({
              text: this.createPathInput,
              placeholder: $r('app.string.files_new_path_placeholder')
            })
              .attributeModifier(
                orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .height(OrbitTokens.HIT_COMPACT)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .width('100%')
              .onFocus(() => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur(() => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((val: string) => {
                this.createPathInput = val;
              })

            Row({ space: OrbitTokens.SPACE_XS }) {
              Toggle({ type: ToggleType.Switch, isOn: this.createAsDir })
                .selectedColor(this.store.palette.accentPrimaryFill)
                .onChange((checked: boolean) => {
                  this.createAsDir = checked;
                })
              Text($r('app.string.files_create_as_dir'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                .layoutWeight(1)
              Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .enabled(!this.busy && this.createPathInput.trim().length > 0)
                .onClick(() => {
                  void this.handleCreateEntry();
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .padding(OrbitTokens.SPACE_SM)
          .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
        }

        Row({ space: OrbitTokens.SPACE_XS }) {
          Search({ value: this.query, placeholder: $r('app.string.files_filter_placeholder') })
            .attributeModifier(orbitSearchIcons(this.store.palette))
            .layoutWeight(1)
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .backgroundColor(this.store.palette.recessed)
            .fontColor(this.store.palette.fgPrimary)
            .placeholderColor(this.store.palette.fgMuted)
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

          if (this.hiddenFileCount > 0) {
            Button(
              this.showHiddenFiles
                ? $r('app.string.files_hide_dotfiles')
                : $r('app.string.files_show_dotfiles', this.hiddenFileCount),
              { type: ButtonType.Capsule, stateEffect: true }
            )
              .attributeModifier(
                orbitButtonMeta(
                  this.showHiddenFiles ? this.store.palette.accentPrimary : this.store.palette.fgSecondary,
                  this.showHiddenFiles ? this.store.palette.accentPrimarySoft : this.store.palette.subtleSurface
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
              .onClick(() => {
                this.showHiddenFiles = !this.showHiddenFiles;
              })
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .alignItems(VerticalAlign.Center)

        // Clickable directory breadcrumb trail in Browse Mode
        if (!this.isSearching && (this.currentDir.length > 0 || this.files.length > 0)) {
          Scroll() {
            Row({ space: OrbitTokens.SPACE_XS }) {
              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Row({ space: 4 }) {
                  OrbitIcon({
                    icon: $r('app.media.ic_lucide_folder'),
                    iconSize: 13,
                    iconColor: this.currentDir.length === 0
                      ? this.store.palette.accentPrimary
                      : this.store.palette.iconSecondary
                  })
                  Text(
                    this.tab.cwd !== null && this.tab.cwd.length > 0
                      ? basenameOfPath(this.tab.cwd)
                      : $r('app.string.files_root_dir')
                  )
                    .attributeModifier(
                      orbitTextMeta(
                        this.currentDir.length === 0
                          ? this.store.palette.accentPrimary
                          : this.store.palette.fgSecondary,
                        this.currentDir.length === 0 ? FontWeight.Medium : FontWeight.Normal
                      )
                    )
                    .maxLines(1)
                }
              }
              .constraintSize({ minHeight: 36 })
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
              .backgroundColor(
                this.currentDir.length === 0
                  ? this.store.palette.accentPrimarySoft
                  : this.store.palette.subtleSurface
              )
              .onClick(() => {
                this.navigateToDirectory('');
              })

              ForEach(
                this.breadcrumbSegments,
                (seg: string, idx: number) => {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Text('/')
                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                    Button(seg, { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(
                          idx === this.breadcrumbSegments.length - 1
                            ? this.store.palette.accentPrimary
                            : this.store.palette.fgSecondary,
                          idx === this.breadcrumbSegments.length - 1
                            ? this.store.palette.accentPrimarySoft
                            : this.store.palette.subtleSurface
                        )
                      )
                      .constraintSize({ minHeight: 36 })
                      .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                      .onClick(() => {
                        this.navigateToDirectory(this.breadcrumbPrefixAt(idx));
                      })
                  }
                  .alignItems(VerticalAlign.Center)
                },
                (seg: string, idx: number): string => `crumb_${idx}_${seg}`
              )
            }
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .alignItems(VerticalAlign.Center)
          }
          .align(Alignment.Start)
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')
        }

        if (this.isSearching) {
          // Search Results Mode across entire workspace
          Row({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.files_search_count', this.allSearchMatches.length))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })

          if (this.visibleSearchMatches.length === 0) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Blank()
              OrbitIcon({
                icon: $r('app.media.ic_lucide_search'),
                iconSize: 26,
                iconColor: this.store.palette.fgMuted
              })
              Text($r('app.string.files_no_search_matches'))
                .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
              Blank()
            }
            .width('100%')
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Center)
          } else {
            List({ space: OrbitTokens.SPACE_XS, scroller: this.listScroller }) {
              Repeat<string>(this.visibleSearchMatches)
                .each((ri: RepeatItem<string>) => {
                  ListItem() {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        OrbitIcon({
                          icon: resolveSemanticFileSymbol(basenameOfPath(ri.item)),
                          iconSize: 15,
                          iconColor: this.store.palette.iconSecondary
                        })
                        Column({ space: 2 }) {
                          Text(basenameOfPath(ri.item))
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          if (ri.item.indexOf('/') >= 0) {
                            Text(middleEllipsizePath(ri.item, 44))
                              .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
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
                    .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
                    .onClick(() => {
                      dismissHarmonyKeyboard(this.getUIContext());
                      this.activePreviewPath = ri.item;
                    })
                  }
                })
                .key((p: string): string => `sf_search_${p}`)
                .virtualScroll()

              if (this.allSearchMatches.length > this.visibleSearchMatches.length) {
                ListItem() {
                  Button(
                    $r(
                      'app.string.files_show_more',
                      this.visibleSearchMatches.length,
                      this.allSearchMatches.length
                    ),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft)
                    )
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .margin({ top: OrbitTokens.SPACE_XS })
                    .onClick(() => {
                      this.visibleLimit += 250;
                    })
                }
              }
            }
            .width('100%')
            .layoutWeight(1)
            .cachedCount(6)
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
            })
            .scrollBar(BarState.Auto)
            .edgeEffect(EdgeEffect.Spring)
            .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          }
        } else if (this.visibleDirectoryEntries.length === 0) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Blank()
            OrbitIcon({
              icon: $r('app.media.ic_lucide_folder'),
              iconSize: 26,
              iconColor: this.store.palette.fgMuted
            })
            Text($r('app.string.files_empty_indexed'))
              .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
            if (this.currentDir.length > 0) {
              Button($r('app.string.files_up_one_level'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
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
                    OrbitIcon({
                      icon: $r('app.media.ic_lucide_chevron_left'),
                      iconSize: 15,
                      iconColor: this.store.palette.accentPrimary
                    })
                    Text($r('app.string.files_up_one_level'))
                      .attributeModifier(orbitTextSubhead(this.store.palette.accentPrimary, FontWeight.Medium))
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .backgroundColor(this.store.palette.subtleSurface)
                .onClick(() => {
                  this.navigateUpDirectory();
                })
              }
            }

            Repeat<OrbitFileTreeEntry>(this.visibleDirectoryEntries)
              .each((ri: RepeatItem<OrbitFileTreeEntry>) => {
                ListItem() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      OrbitIcon({
                        icon: ri.item.isDir
                          ? $r('app.media.ic_lucide_folder')
                          : resolveSemanticFileSymbol(ri.item.name),
                        iconSize: 16,
                        iconColor: ri.item.isDir
                          ? this.store.palette.accentPrimary
                          : this.store.palette.iconSecondary
                      })
                      Text(ri.item.name)
                        .attributeModifier(
                          orbitTextSubhead(
                            this.store.palette.fgPrimary,
                            ri.item.isDir ? FontWeight.Medium : FontWeight.Normal
                          )
                        )
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                      if (ri.item.isDir) {
                        Text(`${ri.item.childFileCount}`)
                          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                        OrbitIcon({
                          icon: $r('app.media.ic_lucide_chevron_right'),
                          iconSize: 14,
                          iconColor: this.store.palette.fgMuted
                        })
                      }
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
                  .onClick(() => {
                    dismissHarmonyKeyboard(this.getUIContext());
                    if (ri.item.isDir) {
                      this.navigateToDirectory(ri.item.fullPath);
                    } else {
                      this.activePreviewPath = ri.item.fullPath;
                    }
                  })
                }
              })
              .key((entry: OrbitFileTreeEntry): string => `tree_${this.currentDir}_${entry.key}`)
              .virtualScroll()

            if (this.allDirectoryEntries.length > this.visibleDirectoryEntries.length) {
              ListItem() {
                Button(
                  $r(
                    'app.string.files_show_more',
                    this.visibleDirectoryEntries.length,
                    this.allDirectoryEntries.length
                  ),
                  { type: ButtonType.Capsule, stateEffect: true }
                )
                  .attributeModifier(
                    orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft)
                  )
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .margin({ top: OrbitTokens.SPACE_XS })
                  .onClick(() => {
                    this.visibleLimit += 250;
                  })
              }
            }
          }
          .width('100%')
          .layoutWeight(1)
          .cachedCount(6)
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
          })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.store.palette.canvas)
    }
  }
}

/**
 * Scoped File Viewer & Concurrency-Safe Editor tab (`kind === 'file'` or in-place inside `Files`).
 * - BUG-007: True monospace font, horizontal scroll + wrap toggle, relative path & `< 返回`,
 *   progressive `加载全文` preserving syntax highlighting, line numbers, and scroll position.
 * - BUG-008: Accurate MIME/kind badge + real inline `<Image>` preview + tap for full-screen Lightbox.
 * - BUG-010: Persists unsaved edit drafts per file & confirms before discarding unsaved edits.
 * - Codex #5/#12: Preserves exact rename paths (no `.trim()`), chunk continuation on Markdown too.
 */
@ComponentV2
export struct OrbitScopedFileViewerTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param inPlaceBackMode: boolean = false;
  @Event onBackToFiles: () => void = () => {};
  @Event onFileDeleted: () => void = () => {};
  @Event onFileRenamed: (nextPath: string) => void = (_p: string) => {};

  @Local private fileView: WorkspaceFileViewDto | null = null;
  @Local private loadedTarget: OrbitFileTarget | null = null;
  @Local private loading: boolean = false;
  @Local private saving: boolean = false;
  @Local private editing: boolean = false;
  @Local private editingTarget: OrbitFileTarget | null = null;
  @Local private editingEtag: string | null = null;
  @Local private draftContent: string = '';
  @Local private conflictNotice: string = '';
  @Local private showRenameForm: boolean = false;
  @Local private renameInput: string = '';
  @Local private confirmDelete: boolean = false;
  @Local private cappedHighlight: HighlightedCodeDto | null = null;
  @Local private visibleCodeLines: HighlightedLineDto[] = [];
  @Local private totalLoadedLineCount: number = 0;
  @Local private showFullFile: boolean = false;
  @Local private wrapLines: boolean = false;
  @Local private codeMaxLineChars: number = 80;
  @Local private codeViewportWidthVp: number = 340;
  @Local private loadingChunk: boolean = false;
  @Local private chunkConflictError: boolean = false;
  @Local private chunkBinaryTailLocked: boolean = false;
  @Local private chunkSequenceLocked: boolean = false;
  @Local private loadedByteOffset: number = 0;

  private lastScopeKey: string = '';
  private lastTabId: string = '';
  private lastTarget: OrbitFileTarget | null = null;
  private loadSeq: number = 0;
  private disposed: boolean = false;
  private codeScroller: Scroller = new Scroller();
  private hCodeScroller: Scroller = new Scroller();
  @Local private store: OrbitHarmonyStore = orbitRuntime();

  private effectiveScopeKey(): string {
    const clean = this.scopeKey.trim();
    return clean.length > 0 ? clean : this.store.sidePanelStore.activeScopeKey;
  }

  private currentTarget(): OrbitFileTarget {
    const hostId = this.tab.hostId.trim();
    const cwd = nonBlankPath(this.tab.cwd);
    const path = nonBlankPath(this.tab.path);
    return {
      hostId: hostId,
      cwd: cwd,
      path: path
    };
  }

  private draftStorageKeyFor(target: OrbitFileTarget | null): string {
    if (target === null) {
      return '';
    }
    return encodeSidePanelKeyTuple(['file_draft', target.hostId, target.cwd, target.path]);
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

  private resetForTargetSwitch(): void {
    this.loadSeq += 1;
    this.fileView = null;
    this.loadedTarget = null;
    this.loading = false;
    this.saving = false;
    this.editing = false;
    this.editingTarget = null;
    this.editingEtag = null;
    this.draftContent = '';
    this.conflictNotice = '';
    this.showRenameForm = false;
    this.renameInput = '';
    this.confirmDelete = false;
    this.cappedHighlight = null;
    this.visibleCodeLines = [];
    this.totalLoadedLineCount = 0;
    this.showFullFile = false;
    this.codeMaxLineChars = 80;
    this.loadingChunk = false;
    this.chunkConflictError = false;
    this.chunkBinaryTailLocked = false;
    this.chunkSequenceLocked = false;
    this.loadedByteOffset = 0;
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastScopeKey = this.scopeKey;
    this.lastTabId = this.tab.tabId;
    this.lastTarget = this.currentTarget();
    this.store.registerFileViewerBackHandler((): boolean => {
      this.navigateBackToFilesList();
      return true;
    });
    void this.loadFile();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.loadSeq += 1;
    this.store.registerFileViewerBackHandler(null);
  }

  @Monitor('tab', 'scopeKey')
  onTabChanged(_mon: IMonitor): void {
    const nextTarget = this.currentTarget();
    if (
      this.scopeKey === this.lastScopeKey &&
      this.tab.tabId === this.lastTabId &&
      this.targetsEqual(this.lastTarget, nextTarget)
    ) {
      return;
    }
    this.lastScopeKey = this.scopeKey;
    this.lastTabId = this.tab.tabId;
    this.lastTarget = nextTarget;
    this.resetForTargetSwitch();
    void this.loadFile();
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

  @Computed
  get canEditCurrentFile(): boolean {
    return this.isTargetReady && this.fileView !== null && isWorkspaceFileEditable(this.fileView);
  }

  @Computed
  get hasDirtyEditDraft(): boolean {
    return this.editing && this.fileView !== null && this.draftContent !== this.fileView.content;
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

  private resolveHeaderMetaBadge(view: WorkspaceFileViewDto): string {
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
    const linesSuffix = this.totalLoadedLineCount > 0 ? ` · ${this.totalLoadedLineCount} 行` : '';
    return `${view.language} · ${sizeStr}${linesSuffix}`;
  }

  private resolveImageDataUri(view: WorkspaceFileViewDto): string {
    if (view.content_kind !== 'image' || view.truncated || view.content.length === 0) {
      return '';
    }
    const mime = (view.mime_type !== null && view.mime_type.trim().length > 0)
      ? view.mime_type.trim()
      : 'image/png';
    return `data:${mime};base64,${view.content}`;
  }

  private fastCountLinesAndMaxChars(text: string): [number, number] {
    if (text.length === 0) {
      return [0, 40];
    }
    let lines = 1;
    let maxChars = 40;
    let curChars = 0;
    const len = text.length;
    for (let i = 0; i < len; i++) {
      if (text.charCodeAt(i) === 10) {
        if (curChars > maxChars) {
          maxChars = curChars;
        }
        curChars = 0;
        if (i < len - 1) {
          lines += 1;
        }
      } else {
        curChars += 1;
      }
    }
    if (curChars > maxChars) {
      maxChars = curChars;
    }
    return [lines, maxChars];
  }

  private buildPlainCodeLines(content: string, fromIndex0: number, limitCount: number): HighlightedLineDto[] {
    if (content.length === 0) {
      return [];
    }
    const rawLines = content.split('\n');
    if (rawLines.length > 0 && rawLines[rawLines.length - 1] === '' && content.endsWith('\n')) {
      rawLines.pop();
    }
    const end = limitCount > 0 ? Math.min(rawLines.length, fromIndex0 + limitCount) : rawLines.length;
    const out: HighlightedLineDto[] = [];
    for (let i = fromIndex0; i < end; i++) {
      out.push({
        line_number: i + 1,
        tokens: [
          {
            text: rawLines[i],
            fg_hex: '',
            light_fg_hex: '',
            bold: false,
            italic: false
          }
        ]
      });
    }
    return out;
  }

  private populateInitialCodeLines(view: WorkspaceFileViewDto): void {
    const metrics = this.fastCountLinesAndMaxChars(view.content);
    this.totalLoadedLineCount = metrics[0];
    this.codeMaxLineChars = metrics[1];

    if (view.content_kind !== 'text' || view.language.toLowerCase() === 'markdown' || view.content.length === 0) {
      this.cappedHighlight = null;
      this.visibleCodeLines = [];
      return;
    }

    let highlighted: HighlightedLineDto[] = [];
    let truncatedFlag = false;
    if (view.highlighted_lines.length > 0) {
      highlighted = view.highlighted_lines.length > 250
        ? view.highlighted_lines.slice(0, 250)
        : view.highlighted_lines;
      truncatedFlag = view.highlight_truncated === true || this.totalLoadedLineCount > highlighted.length;
    } else if (view.language.toLowerCase() !== 'text') {
      const hl = this.store.highlightScopedWorkspaceCode(view.language, view.content, 250);
      if (hl !== null && hl.lines.length > 0) {
        highlighted = hl.lines;
        truncatedFlag = hl.truncated || this.totalLoadedLineCount > highlighted.length;
      }
    }

    if (highlighted.length === 0) {
      // Plain text files (e.g. `.dockerignore`, `.env`, `LICENSE`): show numbered monospace lines.
      highlighted = this.buildPlainCodeLines(view.content, 0, 400);
      truncatedFlag = this.totalLoadedLineCount > highlighted.length;
    }

    this.visibleCodeLines = highlighted;
    this.cappedHighlight = {
      language: view.language,
      lines: highlighted,
      total_lines: Math.max(this.totalLoadedLineCount, highlighted.length),
      total_lines_exact: !view.truncated,
      truncated: truncatedFlag
    };
    this.showFullFile = !truncatedFlag;
  }

  private expandFullCodeLinesInPlace(): void {
    if (this.fileView === null || this.fileView.content_kind !== 'text') {
      return;
    }
    const view = this.fileView;
    const metrics = this.fastCountLinesAndMaxChars(view.content);
    this.totalLoadedLineCount = metrics[0];
    this.codeMaxLineChars = metrics[1];

    // Preserve syntax highlighting up to 1,500 lines and append remaining lines with line numbers
    // into the SAME virtualized List so scroll offset and highlighting are NEVER lost (BUG-007).
    let baseHighlighted: HighlightedLineDto[] = this.visibleCodeLines;
    if (view.language.toLowerCase() !== 'text') {
      const expandedHl = this.store.highlightScopedWorkspaceCode(view.language, view.content, 1500);
      if (expandedHl !== null && expandedHl.lines.length >= baseHighlighted.length) {
        baseHighlighted = expandedHl.lines;
      }
    }
    let fullLines: HighlightedLineDto[] = baseHighlighted;
    if (this.totalLoadedLineCount > baseHighlighted.length) {
      const tail = this.buildPlainCodeLines(view.content, baseHighlighted.length, 0);
      fullLines = baseHighlighted.concat(tail);
    }
    this.visibleCodeLines = fullLines;
    this.showFullFile = true;
    this.cappedHighlight = {
      language: view.language,
      lines: fullLines,
      total_lines: Math.max(this.totalLoadedLineCount, fullLines.length),
      total_lines_exact: !view.truncated,
      truncated: false
    };
  }

  private computedCodeContentWidthVp(): number {
    const needed = Math.round(this.codeMaxLineChars * 7.6 + 76);
    return Math.max(this.codeViewportWidthVp, Math.min(2600, needed));
  }

  private get canLoadNextChunk(): boolean {
    if (
      this.fileView === null ||
      !this.fileView.truncated ||
      this.loadingChunk ||
      this.chunkConflictError ||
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
    this.loadSeq += 1;
    const seq = this.loadSeq;
    this.fileView = null;
    this.loadedTarget = null;
    this.conflictNotice = '';
    this.chunkConflictError = false;
    this.chunkBinaryTailLocked = false;
    this.chunkSequenceLocked = false;
    this.loadingChunk = false;
    this.loadedByteOffset = 0;

    if (target.hostId.length === 0 || target.cwd.length === 0 || target.path.length === 0) {
      this.loading = false;
      return;
    }

    this.loading = true;
    this.cappedHighlight = null;
    this.visibleCodeLines = [];
    this.showFullFile = false;
    const view = await this.store.readScopedWorkspaceFile(target.hostId, target.cwd, target.path);
    if (!this.disposed && seq === this.loadSeq && this.matchesCurrentTarget(target)) {
      this.fileView = view;
      this.loadedTarget = view !== null ? target : null;
      if (view !== null) {
        this.loadedByteOffset = view.next_offset_bytes !== undefined && view.next_offset_bytes > 0
          ? view.next_offset_bytes
          : view.content.length;
        this.populateInitialCodeLines(view);
        // Restore unsaved edit draft automatically if user switched tabs and returned (BUG-010).
        const savedDraft = this.store.getFileEditDraft(this.draftStorageKeyFor(target));
        if (savedDraft !== null && isWorkspaceFileEditable(view)) {
          this.editingTarget = {
            hostId: target.hostId,
            cwd: target.cwd,
            path: target.path
          };
          this.editingEtag = view.etag !== undefined && view.etag !== null && view.etag.length > 0
            ? view.etag
            : null;
          this.draftContent = savedDraft;
          this.editing = true;
        }
      }
      this.loading = false;
    }
  }

  private async loadNextFileChunk(): Promise<void> {
    if (!this.isTargetReady || !this.canLoadNextChunk || this.fileView === null) {
      return;
    }
    const target = this.currentTarget();
    const seq = this.loadSeq;
    const expectedEtag = (this.fileView.etag ?? '').trim();
    const offset = this.loadedByteOffset;
    this.loadingChunk = true;
    const res = await this.store.readScopedWorkspaceFileChunk({
      host_id: target.hostId,
      cwd: target.cwd,
      path: target.path,
      offset_bytes: offset,
      max_bytes: 2 * 1024 * 1024,
      expected_etag: expectedEtag
    });
    if (this.disposed || seq !== this.loadSeq || !this.matchesCurrentTarget(target) || this.fileView === null) {
      return;
    }
    this.loadingChunk = false;
    if (!res.ok || res.data === null) {
      this.store.showToastResource($r('app.string.files_chunk_load_failed'), true, res.errorDetail);
      return;
    }
    const mergeRes = mergeWorkspaceFileChunk(
      this.fileView,
      offset,
      res.data,
      target.hostId,
      target.cwd,
      target.path,
      expectedEtag
    );
    this.fileView = mergeRes.mergedView;
    this.loadedByteOffset = mergeRes.nextLoadedRawBytes;
    if (!mergeRes.ok) {
      if (mergeRes.etagMismatch) {
        this.chunkConflictError = true;
        this.store.showToastResource($r('app.string.files_chunk_etag_conflict'), true);
      } else if (mergeRes.binaryTail) {
        this.chunkBinaryTailLocked = true;
        this.store.showToastResource($r('app.string.files_chunk_binary_tail_locked'), true);
      } else {
        this.chunkSequenceLocked = true;
        this.store.showToastResource($r('app.string.files_chunk_incomplete_locked'), true);
      }
      return;
    }
    this.expandFullCodeLinesInPlace();
  }

  private tokenColorForTheme(tok: HighlightedTokenDto): ResourceColor {
    if (this.store.palette.isDark) {
      return tok.fg_hex.length > 0 ? tok.fg_hex : this.store.palette.fgPrimary;
    }
    const light = tok.light_fg_hex !== undefined && tok.light_fg_hex.length > 0 ? tok.light_fg_hex : tok.fg_hex;
    return light.length > 0 ? light : this.store.palette.fgPrimary;
  }

  private beginEdit(): void {
    if (!this.canEditCurrentFile || this.fileView === null || this.loadedTarget === null) {
      return;
    }
    this.editingTarget = {
      hostId: this.loadedTarget.hostId,
      cwd: this.loadedTarget.cwd,
      path: this.loadedTarget.path
    };
    this.editingEtag = this.fileView.etag !== undefined && this.fileView.etag !== null && this.fileView.etag.length > 0
      ? this.fileView.etag
      : null;
    const saved = this.store.getFileEditDraft(this.draftStorageKeyFor(this.loadedTarget));
    this.draftContent = saved !== null ? saved : this.fileView.content;
    this.conflictNotice = '';
    this.showRenameForm = false;
    this.confirmDelete = false;
    this.editing = true;
  }

  private requestCancelEdit(): void {
    const finishCancel = (): void => {
      this.store.setFileEditDraft(this.draftStorageKeyFor(this.editingTarget ?? this.loadedTarget), null);
      this.editing = false;
      this.editingTarget = null;
      this.conflictNotice = '';
    };
    if (!this.hasDirtyEditDraft) {
      finishCancel();
      return;
    }
    this.getUIContext().showAlertDialog({
      title: $r('app.string.sidepanel_unsaved_title'),
      message: $r('app.string.sidepanel_unsaved_message'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: $r('app.string.sidepanel_keep_editing'),
        action: () => {}
      },
      secondaryButton: {
        value: $r('app.string.sidepanel_discard_changes'),
        fontColor: this.store.palette.statusDanger,
        action: () => {
          finishCancel();
        }
      }
    });
  }

  private async saveFile(forceOverwrite: boolean): Promise<void> {
    if (!this.editing || this.saving || !this.isTargetReady) {
      return;
    }
    const target = this.currentTarget();
    if (
      target.hostId.length === 0 ||
      target.cwd.length === 0 ||
      target.path.length === 0 ||
      !this.targetsEqual(this.editingTarget, target) ||
      !this.targetsEqual(this.loadedTarget, target)
    ) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    const saveSeq = this.loadSeq;
    const body = this.draftContent;
    const expectedEtag = forceOverwrite ? null : this.editingEtag;
    this.saving = true;
    const outcome: OrbitWorkspaceFileWriteOutcome = await this.store.saveScopedWorkspaceFile(
      target.hostId,
      target.cwd,
      target.path,
      body,
      expectedEtag,
      forceOverwrite
    );
    if (this.disposed || saveSeq !== this.loadSeq || !this.matchesCurrentTarget(target)) {
      return;
    }
    this.saving = false;
    if (outcome.conflict) {
      this.conflictNotice = outcome.errorMessage.length > 0
        ? outcome.errorMessage
        : 'File changed on host since it was opened.';
      return;
    }
    if (outcome.ok) {
      this.store.setFileEditDraft(this.draftStorageKeyFor(target), null);
      this.editing = false;
      this.editingTarget = null;
      this.editingEtag = null;
      this.conflictNotice = '';
      await this.loadFile();
    }
  }

  private async handleRename(): Promise<void> {
    if (!this.isTargetReady || this.saving) {
      return;
    }
    const target = this.currentTarget();
    // Preserve exact rename path (only reject whitespace-only input; Codex #5).
    const nextPath = this.renameInput;
    if (nextPath.trim().length === 0 || nextPath === target.path) {
      this.showRenameForm = false;
      return;
    }
    const originScopeKey = this.effectiveScopeKey();
    const oldTabId = this.tab.tabId;
    const originAgentId = this.tab.agentId;
    const originCwd = this.tab.cwd;
    const originParentHostId = this.tab.parentHostId;
    const originParentAgentId = this.tab.parentAgentId;
    dismissHarmonyKeyboard(this.getUIContext());
    const seq = this.loadSeq;
    this.saving = true;
    const ok = await this.store.renameScopedWorkspaceEntry(target.hostId, target.cwd, target.path, nextPath);
    if (this.disposed || seq !== this.loadSeq || !this.matchesCurrentTarget(target)) {
      return;
    }
    this.saving = false;
    if (ok) {
      this.showRenameForm = false;
      if (this.inPlaceBackMode) {
        this.onFileRenamed(nextPath);
      } else {
        const renamedTab: OrbitSidePanelTab = {
          tabId: canonicalFileTabId(target.hostId, target.cwd, nextPath),
          kind: 'file',
          hostId: target.hostId,
          agentId: originAgentId,
          cwd: originCwd,
          path: nextPath,
          parentHostId: originParentHostId,
          parentAgentId: originParentAgentId,
          title: basenameOfPath(nextPath),
          closable: true
        };
        this.store.sidePanelStore.openTabInScope(originScopeKey, renamedTab, { source: 'user', activate: true });
        this.store.sidePanelStore.closeTabInScope(originScopeKey, oldTabId);
      }
    }
  }

  private async handleDelete(): Promise<void> {
    if (!this.isTargetReady || this.saving) {
      return;
    }
    const target = this.currentTarget();
    const originScopeKey = this.effectiveScopeKey();
    const oldTabId = this.tab.tabId;
    const seq = this.loadSeq;
    this.saving = true;
    const ok = await this.store.deleteScopedWorkspaceEntry(target.hostId, target.cwd, target.path);
    if (this.disposed || seq !== this.loadSeq || !this.matchesCurrentTarget(target)) {
      return;
    }
    this.saving = false;
    if (ok) {
      this.store.setFileEditDraft(this.draftStorageKeyFor(target), null);
      this.confirmDelete = false;
      if (this.inPlaceBackMode) {
        this.onFileDeleted();
      } else {
        this.store.sidePanelStore.closeTabInScope(originScopeKey, oldTabId);
      }
    }
  }

  @Builder
  private renderChunkAndTruncatedBanner() {
    if (this.fileView !== null) {
      if (this.chunkConflictError) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.files_chunk_etag_conflict'))
            .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
            .layoutWeight(1)
          Button($r('app.string.files_reload_disk'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.statusDanger))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .onClick(() => {
              void this.loadFile();
            })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .backgroundColor(this.store.palette.statusDangerSoft)
        .alignItems(VerticalAlign.Center)
      } else if (this.chunkBinaryTailLocked || this.chunkSequenceLocked) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text(
            this.chunkBinaryTailLocked
              ? $r('app.string.files_chunk_binary_tail_locked')
              : $r('app.string.files_chunk_incomplete_locked')
          )
            .attributeModifier(orbitTextMeta(this.store.palette.statusWarning))
            .layoutWeight(1)
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .backgroundColor(this.store.palette.statusWarningSoft)
        .alignItems(VerticalAlign.Center)
      } else if (this.fileView.truncated) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text(
            this.canLoadNextChunk || this.loadingChunk
              ? $r(
                  'app.string.files_source_truncated_banner',
                  this.formatBytes(this.loadedByteOffset),
                  this.formatBytes(this.fileView.size_bytes)
                )
              : $r(
                  'app.string.files_chunk_limit_reached',
                  this.formatBytes(this.loadedByteOffset),
                  this.formatBytes(this.fileView.size_bytes)
                )
          )
            .attributeModifier(orbitTextMeta(this.store.palette.statusWarning))
            .layoutWeight(1)
          if (this.canLoadNextChunk || this.loadingChunk) {
            Button(
              this.loadingChunk
                ? $r('app.string.files_loading_chunk')
                : $r('app.string.files_load_next_chunk'),
              { type: ButtonType.Capsule, stateEffect: true }
            )
              .attributeModifier(
                orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft)
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .enabled(!this.loadingChunk)
              .onClick(() => {
                void this.loadNextFileChunk();
              })
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .backgroundColor(this.store.palette.subtleSurface)
        .alignItems(VerticalAlign.Center)
      }
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_XS }) {
      // Top file header with `< 返回`, basename, relative path & primary action bar
      Row({ space: OrbitTokens.SPACE_XS }) {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_chevron_left'),
            iconSize: 16,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.files_back_to_list'))
        .onClick(() => {
          this.navigateBackToFilesList();
        })

        Column({ space: 2 }) {
          Text(this.tab.path !== null && this.tab.path.length > 0 ? basenameOfPath(this.tab.path) : this.tab.title)
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(
            this.isTargetReady && this.fileView !== null
              ? this.resolveHeaderMetaBadge(this.fileView)
              : (this.tab.path !== null ? middleEllipsizePath(this.tab.path, 38) : '')
          )
            .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.isTargetReady && this.fileView !== null) {
          if (this.editing) {
            Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .enabled(!this.saving)
              .onClick(() => {
                this.requestCancelEdit();
              })
            Button(
              this.saving ? $r('app.string.action_saving') : $r('app.string.action_save'),
              { type: ButtonType.Capsule, stateEffect: true }
            )
              .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .enabled(!this.saving)
              .onClick(() => {
                void this.saveFile(false);
              })
          } else {
            if (this.canEditCurrentFile) {
              Button($r('app.string.action_edit'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .onClick(() => {
                  this.beginEdit();
                })
            }
            if (this.fileView.content_kind === 'text') {
              Button($r('app.string.files_action_quote'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .onClick(() => {
                  if (this.isTargetReady && this.fileView !== null && this.loadedTarget !== null) {
                    this.store.quoteScopedFileIntoComposer(
                      this.loadedTarget.hostId,
                      this.loadedTarget.cwd,
                      this.fileView.path,
                      this.fileView.content
                    );
                  }
                })
            }
          }
        }
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      // Relative directory path breadcrumb subtitle
      if (this.tab.path !== null && this.tab.path.indexOf('/') >= 0) {
        Text(middleEllipsizePath(this.tab.path, 52))
          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      }

      // Secondary file actions: Copy, Wrap toggle, Rename, Delete, Reload
      if (this.isTargetReady && this.fileView !== null && !this.editing) {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            if (this.fileView.content_kind === 'text') {
              Button($r('app.string.action_copy'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .onClick(() => {
                  if (this.isTargetReady && this.fileView !== null) {
                    this.store.copyToClipboard(this.fileView.content, `Copied ${basenameOfPath(this.fileView.path)}`);
                  }
                })

              if (this.fileView.language.toLowerCase() !== 'markdown') {
                Button(
                  this.wrapLines ? $r('app.string.files_code_nowrap') : $r('app.string.files_code_wrap'),
                  { type: ButtonType.Capsule, stateEffect: true }
                )
                  .attributeModifier(
                    orbitButtonMeta(
                      this.wrapLines ? this.store.palette.accentPrimary : this.store.palette.fgSecondary,
                      this.wrapLines ? this.store.palette.accentPrimarySoft : this.store.palette.subtleSurface
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                  .onClick(() => {
                    this.wrapLines = !this.wrapLines;
                  })
              }
            }

            Button($r('app.string.action_rename'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .enabled(!this.saving)
              .onClick(() => {
                this.renameInput = this.tab.path !== null ? this.tab.path : '';
                this.showRenameForm = !this.showRenameForm;
                this.confirmDelete = false;
              })

            Button($r('app.string.action_delete'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .enabled(!this.saving)
              .onClick(() => {
                this.confirmDelete = !this.confirmDelete;
                this.showRenameForm = false;
              })

            Button({ type: ButtonType.Circle, stateEffect: true }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_refresh_cw'),
                iconSize: 15,
                iconColor: this.store.palette.iconPrimary
              })
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
            .padding(0)
            .backgroundColor(this.store.palette.subtleSurface)
            .accessibilityText($r('app.string.files_reload_file_aria'))
            .onClick(() => {
              void this.loadFile();
            })
          }
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .alignItems(VerticalAlign.Center)
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
      }

      if (this.showRenameForm && this.isTargetReady) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          TextInput({ text: this.renameInput, placeholder: $r('app.string.files_new_path_placeholder') })
            .attributeModifier(
              orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
            )
            .height(OrbitTokens.HIT_COMPACT)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .layoutWeight(1)
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string) => {
              this.renameInput = val;
            })
          Button($r('app.string.action_confirm'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .enabled(!this.saving)
            .onClick(() => {
              void this.handleRename();
            })
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      }

      if (this.confirmDelete && this.isTargetReady) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.files_confirm_delete', basenameOfPath(this.tab.path ?? '')))
            .attributeModifier(orbitTextMeta(this.store.palette.statusDanger, FontWeight.Medium))
            .layoutWeight(1)
          Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .onClick(() => {
              this.confirmDelete = false;
            })
          Button($r('app.string.action_delete'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.statusDanger))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .enabled(!this.saving)
            .onClick(() => {
              void this.handleDelete();
            })
        }
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .backgroundColor(this.store.palette.statusDangerSoft)
        .borderRadius(OrbitTokens.RADIUS_MD)
      }

      // Optimistic-concurrency Save Conflict Banner (P0-2)
      if (this.conflictNotice.length > 0 && this.editing) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Text(this.conflictNotice)
            .attributeModifier(orbitTextMeta(this.store.palette.statusDanger, FontWeight.Medium))
            .width('100%')
          Row({ space: OrbitTokens.SPACE_XS }) {
            Button($r('app.string.files_reload_disk'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.listCard))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .enabled(!this.saving)
              .onClick(() => {
                this.store.setFileEditDraft(this.draftStorageKeyFor(this.loadedTarget), null);
                this.editing = false;
                this.editingTarget = null;
                this.conflictNotice = '';
                void this.loadFile();
              })
            Button($r('app.string.files_overwrite_anyway'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.statusDanger))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .enabled(!this.saving)
              .onClick(() => {
                void this.saveFile(true);
              })
          }
          .width('100%')
        }
        .padding(OrbitTokens.SPACE_SM)
        .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .backgroundColor(this.store.palette.statusDangerSoft)
        .borderRadius(OrbitTokens.RADIUS_MD)
      }

      // Truncated / Non-editable notices (localized; BUG-008 / BUG-021)
      if (this.isTargetReady && this.fileView !== null) {
        if (this.fileView.content_kind === 'image') {
          Text($r('app.string.files_image_readonly_preview'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        } else if (this.fileView.content_kind !== 'text') {
          Text($r('app.string.files_binary_readonly_notice'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        } else if (this.fileView.truncated) {
          Text($r('app.string.files_truncated_notice'))
            .attributeModifier(orbitTextMeta(this.store.palette.statusWarning))
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        } else if (this.fileView.writable !== true) {
          Text($r('app.string.files_readonly_notice'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        }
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
        Column() {
          Blank()
          Text($r('app.string.files_unavailable_scope'))
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else if (this.editing) {
        TextArea({ text: this.draftContent })
          .fontSize(OrbitTokens.FONT_META)
          .fontFamily(OrbitTokens.FAMILY_MONO)
          .fontColor(this.store.palette.fgPrimary)
          .backgroundColor(this.store.palette.code)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .padding(OrbitTokens.SPACE_SM)
          .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: OrbitTokens.SPACE_MD })
          .layoutWeight(1)
          .onFocus(() => {
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur(() => {
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string) => {
            this.draftContent = val;
            const key = this.draftStorageKeyFor(this.editingTarget ?? this.loadedTarget);
            if (key.length > 0 && this.fileView !== null) {
              this.store.setFileEditDraft(key, val !== this.fileView.content ? val : null);
            }
          })
      } else if (this.fileView.content_kind === 'image') {
        // Real inline image preview + tap to open pinch-to-zoom Lightbox (BUG-008)
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.resolveImageDataUri(this.fileView).length > 0) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Image(this.resolveImageDataUri(this.fileView))
                .objectFit(ImageFit.Contain)
                .width('100%')
                .layoutWeight(1)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .backgroundColor(this.store.palette.recessed)
                .onClick(() => {
                  if (this.fileView !== null) {
                    const uri = this.resolveImageDataUri(this.fileView);
                    if (uri.length > 0) {
                      this.store.openImageViewerModal(uri, basenameOfPath(this.fileView.path));
                    }
                  }
                })

              Text($r('app.string.files_image_tap_lightbox'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            }
            .width('100%')
            .layoutWeight(1)
            .padding(OrbitTokens.SPACE_MD)
            .alignItems(HorizontalAlign.Center)
          } else {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Blank()
              OrbitIcon({
                icon: $r('app.media.ic_lucide_file_image'),
                iconSize: 32,
                iconColor: this.store.palette.fgMuted
              })
              Text(`${basenameOfPath(this.fileView.path)} · ${this.formatBytes(this.fileView.size_bytes)}`)
                .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
              Text($r('app.string.files_image_too_large'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
            iconColor: this.store.palette.fgMuted
          })
          Text(`${basenameOfPath(this.fileView.path)} · ${this.formatBytes(this.fileView.size_bytes)}`)
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else if (this.fileView.markdown_blocks.length > 0 && this.fileView.language.toLowerCase() === 'markdown') {
        Column({ space: 0 }) {
          this.renderChunkAndTruncatedBanner()
          Scroll() {
            Column() {
              RichMarkdownView({
                blocks: this.fileView.markdown_blocks,
                fallbackText: this.fileView.content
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
          .edgeEffect(EdgeEffect.Spring)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        }
        .width('100%')
        .layoutWeight(1)
      } else {
        // Unified persistent virtualized code viewer: monospace font, horizontal scroll OR wrap,
        // preserved syntax highlighting, line numbers, and scroll position across `加载全文` (BUG-007).
        Column({ space: 0 }) {
          this.renderChunkAndTruncatedBanner()

          if (this.cappedHighlight !== null && this.cappedHighlight.truncated && !this.showFullFile) {
            Row({ space: OrbitTokens.SPACE_XS }) {
              Text(
                this.cappedHighlight.total_lines_exact === false
                  ? $r(
                    'app.string.files_preview_capped_lower_bound',
                    this.visibleCodeLines.length,
                    this.cappedHighlight.total_lines
                  )
                  : $r(
                    'app.string.files_preview_capped',
                    this.visibleCodeLines.length,
                    this.cappedHighlight.total_lines
                  )
              )
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                .layoutWeight(1)
              Button($r('app.string.files_load_full'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .onClick(() => {
                  this.expandFullCodeLinesInPlace();
                })
            }
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .backgroundColor(this.store.palette.subtleSurface)
            .alignItems(VerticalAlign.Center)
          }

          if (this.wrapLines) {
            List({ space: 2, scroller: this.codeScroller }) {
              Repeat<HighlightedLineDto>(this.visibleCodeLines)
                .each((ri: RepeatItem<HighlightedLineDto>) => {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text(ri.item.line_number.toString().padStart(4, ' '))
                        .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                        .width(38)
                        .textAlign(TextAlign.End)
                      Text() {
                        ForEach(
                          ri.item.tokens,
                          (tok: HighlightedTokenDto) => {
                            Span(tok.text)
                              .font(orbitSpanMonoFont(tok.bold ? FontWeight.Bold : FontWeight.Normal))
                              .fontColor(this.tokenColorForTheme(tok))
                          },
                          (tok: HighlightedTokenDto, tIdx: number): string =>
                            `${ri.item.line_number}_${tIdx}_${tok.text.length}`
                        )
                      }
                      .fontFamily(OrbitTokens.FAMILY_MONO)
                      .copyOption(CopyOptions.LocalDevice)
                      .layoutWeight(1)
                    }
                    .width('100%')
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                    .alignItems(VerticalAlign.Top)
                  }
                })
                .key((ln: HighlightedLineDto): string => `shl_${fileTargetRenderSig(this.loadedTarget)}_${ln.line_number}`)
                .virtualScroll()
            }
            .width('100%')
            .layoutWeight(1)
            .cachedCount(10)
            .contentStartOffset(OrbitTokens.SPACE_SM)
            .contentEndOffset(Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp))
            .backgroundColor(this.store.palette.code)
            .scrollBar(BarState.Auto)
            .edgeEffect(EdgeEffect.Spring)
            .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          } else {
            Scroll(this.hCodeScroller) {
              List({ space: 2, scroller: this.codeScroller }) {
                Repeat<HighlightedLineDto>(this.visibleCodeLines)
                  .each((ri: RepeatItem<HighlightedLineDto>) => {
                    ListItem() {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Text(ri.item.line_number.toString().padStart(4, ' '))
                          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                          .width(38)
                          .textAlign(TextAlign.End)
                        Text() {
                          ForEach(
                            ri.item.tokens,
                            (tok: HighlightedTokenDto) => {
                              Span(tok.text)
                                .font(orbitSpanMonoFont(tok.bold ? FontWeight.Bold : FontWeight.Normal))
                                .fontColor(this.tokenColorForTheme(tok))
                            },
                            (tok: HighlightedTokenDto, tIdx: number): string =>
                              `${ri.item.line_number}_${tIdx}_${tok.text.length}`
                          )
                        }
                        .fontFamily(OrbitTokens.FAMILY_MONO)
                        .maxLines(1)
                        .copyOption(CopyOptions.LocalDevice)
                        .layoutWeight(1)
                      }
                      .width('100%')
                      .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_MD })
                      .alignItems(VerticalAlign.Top)
                    }
                  })
                  .key((ln: HighlightedLineDto): string => `shl_${fileTargetRenderSig(this.loadedTarget)}_${ln.line_number}`)
                  .virtualScroll()
              }
              .width(this.computedCodeContentWidthVp())
              .height('100%')
              .cachedCount(10)
              .contentStartOffset(OrbitTokens.SPACE_SM)
              .contentEndOffset(Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp))
              .backgroundColor(this.store.palette.code)
              .scrollBar(BarState.Auto)
              .edgeEffect(EdgeEffect.Spring)
              .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
            }
            .align(Alignment.TopStart)
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Auto)
            .width('100%')
            .layoutWeight(1)
            .backgroundColor(this.store.palette.code)
            .onAreaChange((_oldArea: Area, newArea: Area) => {
              const w = Number(newArea.width);
              if (w > 120 && Math.abs(w - this.codeViewportWidthVp) >= 4) {
                this.codeViewportWidthVp = w;
              }
            })
          }
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}
