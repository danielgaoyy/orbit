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
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { RichMarkdownView } from '../stage/RichMarkdownView';
import { isDirectImagePreviewPath } from '../stage/StageLinkLogic';

import { OrbitScopedFileViewerTabView } from './OrbitScopedFileViewerTab';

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

export function middleEllipsizePath(path: string, maxChars: number = 44): string {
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
              bottom: 0
            })
            .contentEndOffset(
              this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_MD
                : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
            )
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
            bottom: 0
          })
          .contentEndOffset(
            this.store.keyboardHeightVp > 0
              ? OrbitTokens.SPACE_MD
              : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
          )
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
