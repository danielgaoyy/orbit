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
import { middleEllipsizePath } from './OrbitScopedFilesTab';


export const MAX_CODE_CONTENT_WIDTH_VP: number = 4800;

export function resolveActiveMonoFontScale(uiContext: UIContext): number {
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

export interface OrbitFileTarget {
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
  private registeredBackHandler: (() => boolean) | null = null;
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
      const handler = (): boolean => {
        this.navigateBackToFilesList();
        return true;
      };
      this.registeredBackHandler = handler;
      this.store.registerFileViewerBackHandler(handler);
    } else {
      this.registeredBackHandler = null;
      if (this.registeredBackHandler !== null) {
      this.store.clearFileViewerBackHandler(this.registeredBackHandler);
      this.registeredBackHandler = null;
    }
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
