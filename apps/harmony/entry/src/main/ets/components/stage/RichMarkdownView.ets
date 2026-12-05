import { common } from '@kit.AbilityKit';
import { LengthMetrics } from '@kit.ArkUI';
import {
  HighlightedLineDto,
  InlineSpanDto,
  RichBlockDto,
  resolveScopedCwd
} from '../../model/OrbitTypes';
import {
  OrbitInlineSpanModel,
  OrbitRichBlockModel,
  OrbitTableRowModel,
  RenderedQuoteRangeMapping,
  deriveRichBlockKey,
  extractQuotedSourceText
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { openExternalLinkSmart } from '../../model/OrbitDeviceBridge';
import { parseStageLinkTarget, resolveStageFileLinkPath } from './StageLinkLogic';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextMeta,
  orbitTextMono
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton } from '../common/OrbitCommonControls';
import {
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import { DiagramBlockView } from './DiagramBlockView';
import {
  InlineDefaultColorKind,
  buildOrGetCodeStyledString,
  buildOrGetInlineStyledString,
  computeCodeContentFingerprint
} from './OrbitStyledTextCache';

const EMPTY_INLINE_SPANS: InlineSpanDto[] = [];
const UNKEYED_CODE_CACHE_MAX_CHARS: number = 65536;

function estimateDisplayUnits(text: string): number {
  let units = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xDC00 && next <= 0xDFFF) {
        units += 1.8;
        i += 1;
        continue;
      }
    }
    units += code >= 0x2E80 ? 1.7 : 1.0;
  }
  return units;
}

function hashTableSpanKey(cIdx: number, sIdx: number, sp: InlineSpanDto): string {
  let h = 2166136261;
  for (let i = 0; i < sp.text.length; i++) {
    h = Math.imul((h ^ sp.text.charCodeAt(i)) >>> 0, 16777619) >>> 0;
  }
  const flags =
    (sp.bold ? 1 : 0) |
    (sp.italic ? 2 : 0) |
    (sp.strikethrough ? 4 : 0) |
    (sp.inline_code ? 8 : 0);
  return `tc_${cIdx}_${sIdx}_${flags}_${sp.text.length}_${h.toString(36)}_${sp.link_url ?? ''}`;
}

const QUOTE_MENU_ID: string = 'orbit_quote';
const QUOTE_MENU_ITEM_ID: TextMenuItemId = TextMenuItemId.of(QUOTE_MENU_ID);
const QUOTE_TEXT_MENU_ITEM: TextMenuItem = {
  content: $r('app.string.action_quote'),
  id: QUOTE_MENU_ITEM_ID
};

function alignmentToTextAlign(align: string): TextAlign {
  if (align === 'right') {
    return TextAlign.End;
  }
  if (align === 'center') {
    return TextAlign.Center;
  }
  return TextAlign.Start;
}

function alignmentToFlexAlign(align: string): FlexAlign {
  if (align === 'right') {
    return FlexAlign.End;
  }
  if (align === 'center') {
    return FlexAlign.Center;
  }
  return FlexAlign.Start;
}

function resolveBlockTopMargin(blocks: OrbitRichBlockModel[], index: number): number {
  if (index <= 0 || index >= blocks.length) {
    return 0;
  }
  const blk = blocks[index];
  const prev = blocks[index - 1];
  if (blk.kind === 'heading') {
    return blk.level <= 2 ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD;
  }
  if (blk.kind === 'list_item') {
    return prev.kind === 'list_item' ? 6 : OrbitTokens.SPACE_SM;
  }
  if (blk.kind === 'paragraph') {
    return prev.kind === 'heading' ? OrbitTokens.SPACE_SM : OrbitTokens.SPACE_MD;
  }
  return OrbitTokens.SPACE_MD;
}

function resolveInlineColor(kind: InlineDefaultColorKind): ResourceColor {
  if (kind === 'secondary') {
    return ORBIT_COLOR.fgSecondary;
  }
  if (kind === 'muted') {
    return ORBIT_COLOR.fgMuted;
  }
  return ORBIT_COLOR.fgPrimary;
}

/**
 * Ultra-fast 1-node `Repeat`-recyclable text component for plain single-span paragraphs, headings,
 * blockquotes, and list items (zero `ForEach`, zero `Span`, zero `StyledString` overhead).
 */
@ComponentV2
export struct OrbitPlainQuotableText {
  @Param text: string = '';
  @Param colorKind: InlineDefaultColorKind = 'primary';
  @Param headingLevel: number = 0;
  @Param turnIndex: number = 0;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private readonly quoteEditMenu: EditMenuOptions = {
    onCreateMenu: (menuItems: Array<TextMenuItem>): Array<TextMenuItem> => {
      const out: Array<TextMenuItem> = [];
      for (let i = 0; i < menuItems.length; i++) {
        out.push(menuItems[i]);
      }
      out.push(QUOTE_TEXT_MENU_ITEM);
      return out;
    },
    onMenuItemClick: (menuItem: TextMenuItem, textRange: TextRange): boolean => {
      if (menuItem.id.equals(QUOTE_MENU_ITEM_ID)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const s = Math.max(0, Math.min(rawStart, rawEnd));
        const e = Math.min(this.text.length, Math.max(rawStart, rawEnd));
        const selected = (e > s ? this.text.substring(s, e) : this.text).trim();
        if (selected.length > 0) {
          this.store.quoteAssistantReplyIntoComposer(selected, this.turnIndex);
        }
        return true;
      }
      return false;
    }
  };

  build() {
    Text(this.text)
      .width('100%')
      .fontSize(
        this.headingLevel > 0 && this.headingLevel <= 2
          ? OrbitTokens.FONT_SHEET_TITLE
          : OrbitTokens.FONT_BODY
      )
      .fontWeight(
        this.headingLevel > 0
          ? (this.headingLevel <= 3 ? FontWeight.Bold : FontWeight.Medium)
          : FontWeight.Normal
      )
      .fontColor(resolveInlineColor(this.colorKind))
      .lineHeight(
        this.headingLevel > 0
          ? (this.headingLevel <= 2 ? OrbitTokens.LINE_HEIGHT_HEADING : OrbitTokens.LINE_HEIGHT_HEADING_SM)
          : OrbitTokens.LINE_HEIGHT_PROSE
      )
      .letterSpacing(this.headingLevel > 0 && this.headingLevel <= 2 ? -0.15 : 0.15)
      .wordBreak(WordBreak.BREAK_WORD)
      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
      .copyOption(CopyOptions.LocalDevice)
      .editMenuOptions(this.quoteEditMenu)
  }
}

/**
 * `Repeat`-recyclable single-node `StyledString` rich inline Markdown text block.
 * Renders bold, italic, strikethrough, inline code pills, links, and math capsules inside
 * ONE `Text` node (zero `ForEach` / zero `Span` node explosion) with full Quote menu support.
 */
function openStageMarkdownLink(
  store: OrbitHarmonyStore,
  hostContext: common.Context | undefined,
  href: string,
  hostIdOverride: string = '',
  cwdOverride: string = ''
): void {
  const target = parseStageLinkTarget(href);
  if (target === null || target.kind === 'anchor') {
    return;
  }
  const effectiveHostId = hostIdOverride.trim().length > 0
    ? hostIdOverride.trim()
    : store.selectedHostId.trim();
  const effectiveCwd = resolveScopedCwd(effectiveHostId, cwdOverride, store.selectedHostId, store.activeCwd);
  if (target.kind === 'file') {
    const cachedFiles = store.getCachedWorkspaceFilesForScope(effectiveHostId, effectiveCwd);
    const resolvedPath = resolveStageFileLinkPath(
      target.rawPath,
      effectiveCwd,
      cachedFiles
    );
    if (resolvedPath.length > 0) {
      store.openFileExplorerScoped(
        effectiveHostId,
        effectiveCwd,
        resolvedPath,
        target.startLine,
        target.endLine
      );
      return;
    }
  }
  if (
    target.kind === 'external' &&
    openExternalLinkSmart(hostContext, target.url, (url: string): void => {
      store.openExternalBrowserUrl(url);
    })
  ) {
    return;
  }
  store.copyToClipboard(href, $r('app.string.stage_copied_link'));
}

@ComponentV2
export struct OrbitQuotableSpanText {
  @Param rowKey: string = '';
  @Param spans: OrbitInlineSpanModel[] = [];
  @Param contentKey: string = '';
  @Param blockVersion: number = 0;
  @Param renderedPlainText: string = '';
  @Param quoteMappings: RenderedQuoteRangeMapping[] = [];
  @Param colorKind: InlineDefaultColorKind = 'primary';
  @Param headingLevel: number = 0;
  @Param turnIndex: number = 0;
  @Param hostId: string = '';
  @Param cwd: string = '';

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly textController: TextController = new TextController();
  private lastAppliedSig: string = '';
  private isTextAttached: boolean = false;

  private readonly quoteEditMenu: EditMenuOptions = {
    onCreateMenu: (menuItems: Array<TextMenuItem>): Array<TextMenuItem> => {
      const out: Array<TextMenuItem> = [];
      for (let i = 0; i < menuItems.length; i++) {
        out.push(menuItems[i]);
      }
      out.push(QUOTE_TEXT_MENU_ITEM);
      return out;
    },
    onMenuItemClick: (menuItem: TextMenuItem, textRange: TextRange): boolean => {
      if (menuItem.id.equals(QUOTE_MENU_ITEM_ID)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const selected = extractQuotedSourceText(
          this.renderedPlainText,
          this.quoteMappings,
          rawStart,
          rawEnd
        );
        if (selected.length > 0) {
          this.store.quoteAssistantReplyIntoComposer(selected, this.turnIndex);
        }
        return true;
      }
      return false;
    }
  };

  @Monitor('rowKey', 'contentKey', 'blockVersion', 'spans', 'renderedPlainText', 'headingLevel', 'colorKind', 'store.palette')
  onRichTextInputsChanged(_mon: IMonitor): void {
    if (this.isTextAttached) {
      this.applyStyledString(false);
    }
  }

  private handleMarkdownLinkTap(href: string): void {
    this.store.triggerHapticPreset('selection');
    openStageMarkdownLink(
      this.store,
      this.getUIContext().getHostContext(),
      href,
      this.hostId,
      this.cwd
    );
  }

  private applyStyledString(force: boolean): void {
    const isDark = this.store.palette.isDark;
    const sig = `${this.rowKey}|${this.contentKey}|v${this.blockVersion}|h${this.headingLevel}|${this.colorKind}|${isDark ? 1 : 0}|${this.spans.length}|${this.renderedPlainText.length}`;
    if (!force && sig === this.lastAppliedSig) {
      return;
    }
    this.lastAppliedSig = sig;
    const styled = buildOrGetInlineStyledString(
      this.contentKey,
      this.spans,
      this.headingLevel,
      isDark,
      this.colorKind,
      (href: string) => {
        this.handleMarkdownLinkTap(href);
      },
      (tex: string, mathMl: string): void => {
        this.store.triggerHapticPreset('selection');
        this.store.openMathLightbox(tex, mathMl, this.store.palette.isDark);
      }
    );
    try {
      this.textController.setStyledString(styled);
    } catch (_err) {
      // Ignore if controller is not yet attached; `Text.onAppear` re-applies cleanly.
    }
  }

  build() {
    Text(undefined, { controller: this.textController })
      .width('100%')
      .letterSpacing(this.headingLevel > 0 && this.headingLevel <= 2 ? -0.15 : 0.15)
      .wordBreak(WordBreak.BREAK_WORD)
      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
      .copyOption(CopyOptions.LocalDevice)
      .editMenuOptions(this.quoteEditMenu)
      .onAppear(() => {
        this.isTextAttached = true;
        this.applyStyledString(false);
      })
      .onDisAppear(() => {
        this.isTextAttached = false;
        this.lastAppliedSig = '';
      })
  }
}

@ComponentV2
struct MarkdownTableRowView {
  @Param @Require rowModel: OrbitTableRowModel;
  @Param rowIndex: number = 0;
  @Param totalRows: number = 0;
  @Param colIndices: number[] = [];
  @Param colWidths: number[] = [];
  @Param alignments: string[] = [];
  @Param hostId: string = '';
  @Param cwd: string = '';

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private colAlignAt(cIdx: number): string {
    return cIdx < this.alignments.length ? this.alignments[cIdx] : 'left';
  }

  private cellSpansAt(cIdx: number): InlineSpanDto[] {
    return cIdx < this.rowModel.cellSpans.length ? this.rowModel.cellSpans[cIdx] : EMPTY_INLINE_SPANS;
  }

  private cellHasRichFormatting(cIdx: number): boolean {
    const spans = this.cellSpansAt(cIdx);
    for (let i = 0; i < spans.length; i++) {
      const sp = spans[i];
      if (
        (sp.link_url !== null && sp.link_url.length > 0) ||
        sp.bold ||
        sp.italic ||
        sp.strikethrough ||
        sp.inline_code
      ) {
        return true;
      }
    }
    return false;
  }

  build() {
    Row() {
      ForEach(
        this.colIndices,
        (cIdx: number) => {
          Row() {
            if (this.cellHasRichFormatting(cIdx)) {
              Text() {
                ForEach(
                  this.cellSpansAt(cIdx),
                  (sp: InlineSpanDto) => {
                    if (sp.link_url !== null && sp.link_url.length > 0) {
                      Span(sp.inline_code ? `\u202F${sp.text}\u202F` : sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Medium)
                        .fontStyle(sp.italic ? FontStyle.Italic : FontStyle.Normal)
                        .fontColor(ORBIT_COLOR.fgPrimary)
                        .fontFamily(sp.inline_code ? OrbitTokens.FAMILY_MONO : undefined)
                        .textBackgroundStyle({
                          color: sp.inline_code ? ORBIT_COLOR.subtleSurface : Color.Transparent,
                          radius: sp.inline_code ? 4 : 0
                        })
                        .decoration({
                          type: TextDecorationType.Underline,
                          color: ORBIT_COLOR.fgPrimary
                        })
                        .onClick((): void => {
                          if (sp.link_url !== null) {
                            this.store.triggerHapticPreset('selection');
                            openStageMarkdownLink(
                              this.store,
                              this.getUIContext().getHostContext(),
                              sp.link_url,
                              this.hostId,
                              this.cwd
                            );
                          }
                        })
                    } else if (sp.inline_code) {
                      Span(`\u202F${sp.text}\u202F`)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(ORBIT_COLOR.fgPrimary)
                        .fontFamily(OrbitTokens.FAMILY_MONO)
                        .textBackgroundStyle({ color: ORBIT_COLOR.subtleSurface, radius: 4 })
                    } else if (sp.strikethrough) {
                      Span(sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Normal)
                        .fontStyle(sp.italic ? FontStyle.Italic : FontStyle.Normal)
                        .fontColor(ORBIT_COLOR.fgMuted)
                        .decoration({
                          type: TextDecorationType.LineThrough,
                          color: ORBIT_COLOR.fgMuted
                        })
                    } else {
                      Span(sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Normal)
                        .fontStyle(sp.italic ? FontStyle.Italic : FontStyle.Normal)
                        .fontColor(ORBIT_COLOR.fgPrimary)
                    }
                  },
                  (sp: InlineSpanDto, sIdx: number): string => hashTableSpanKey(cIdx, sIdx, sp)
                )
              }
              .width('100%')
              .lineHeight(OrbitTokens.LINE_HEIGHT_META)
              .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
              .wordBreak(WordBreak.BREAK_WORD)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
              .copyOption(CopyOptions.LocalDevice)
            } else {
              Text(cIdx < this.rowModel.cells.length ? this.rowModel.cells[cIdx] : '')
                .width('100%')
                .fontSize(OrbitTokens.FONT_META)
                .fontWeight(FontWeight.Normal)
                .fontColor(ORBIT_COLOR.fgPrimary)
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
                .wordBreak(WordBreak.BREAK_WORD)
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                .copyOption(CopyOptions.LocalDevice)
            }
          }
          .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 112)
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .justifyContent(alignmentToFlexAlign(this.colAlignAt(cIdx)))
          .alignItems(VerticalAlign.Top)
        },
        (cIdx: number): string => `td_${cIdx}`
      )
    }
    .constraintSize({ minWidth: '100%' })
    .alignItems(VerticalAlign.Top)
    .backgroundColor(
      this.rowIndex % 2 === 1 ? ORBIT_COLOR.listCard : ORBIT_COLOR.canvas
    )
    .border({
      width: { bottom: this.rowIndex < this.totalRows - 1 ? OrbitTokens.HAIRLINE : 0 },
      color: ORBIT_COLOR.hairline
    })
  }
}

@ComponentV2
export struct MarkdownTableBox {
  @Param blockId: string = '';
  @Param headers: string[] = [];
  @Param rows: string[][] = [];
  @Param rowModels: OrbitTableRowModel[] = [];
  @Param contentVersion: number = 0;
  @Param alignments: string[] = [];
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Local private viewportWidthVp: number = 0;
  private readonly tableHScroller: Scroller = new Scroller();

  @Monitor('blockId')
  onTableBlockIdChanged(_mon: IMonitor): void {
    try {
      this.tableHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Ignore when scroller is detached during recycle.
    }
  }

  @Computed
  get effectiveRowModels(): OrbitTableRowModel[] {
    if (this.rowModels.length > 0) {
      return this.rowModels;
    }
    const out: OrbitTableRowModel[] = [];
    for (let i = 0; i < this.rows.length; i++) {
      const m = new OrbitTableRowModel(`raw_tr_${i}`, this.rows[i]);
      m.version = this.contentVersion;
      out.push(m);
    }
    return out;
  }

  @Computed
  get colCount(): number {
    let maxCols = this.headers.length;
    const rows = this.effectiveRowModels;
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].cells.length > maxCols) {
        maxCols = rows[i].cells.length;
      }
    }
    return maxCols;
  }

  @Computed
  get colIndices(): number[] {
    const out: number[] = [];
    for (let i = 0; i < this.colCount; i++) {
      out.push(i);
    }
    return out;
  }

  @Computed
  get colWidths(): number[] {
    const widths: number[] = [];
    const rows = this.effectiveRowModels;
    let totalNatural = 0;
    for (let c = 0; c < this.colCount; c++) {
      let maxUnits = c < this.headers.length ? estimateDisplayUnits(this.headers[c]) : 4;
      for (let r = 0; r < rows.length; r++) {
        if (c < rows[r].cells.length) {
          const cellUnits = estimateDisplayUnits(rows[r].cells[c]);
          if (cellUnits > maxUnits) {
            maxUnits = cellUnits;
          }
        }
      }
      const rawVp = Math.ceil((maxUnits * 7.8 + 28) / 4) * 4;
      const clamped = Math.min(264, Math.max(96, rawVp));
      widths.push(clamped);
      totalNatural += clamped;
    }
    const targetVp = Math.floor(this.viewportWidthVp);
    if (widths.length > 0 && targetVp > totalNatural && totalNatural > 0) {
      let assigned = 0;
      for (let c = 0; c < widths.length; c++) {
        if (c === widths.length - 1) {
          widths[c] = Math.max(widths[c], targetVp - assigned);
        } else {
          const expanded = Math.floor((widths[c] * targetVp) / totalNatural);
          widths[c] = expanded;
          assigned += expanded;
        }
      }
    }
    return widths;
  }

  private colAlignAt(cIdx: number): string {
    return cIdx < this.alignments.length ? this.alignments[cIdx] : 'left';
  }

  build() {
    Column() {
      // Place horizontal Scroll directly inside the bordered Column (never inside an auto-height
      // Stack alongside a `height('100%')` sibling, which expands the ListItem to viewport height
      // and leaves large vertical whitespace above & below the table). Use native `fadingEdge`
      // for wide-table horizontal scroll cues with zero extra layout nodes.
      Scroll(this.tableHScroller) {
        Column() {
          if (this.headers.length > 0) {
            Row() {
              ForEach(
                this.colIndices,
                (cIdx: number) => {
                  Row() {
                    Text(cIdx < this.headers.length ? this.headers[cIdx] : '')
                      .width('100%')
                      .fontSize(OrbitTokens.FONT_META)
                      .fontWeight(FontWeight.Bold)
                      .fontColor(ORBIT_COLOR.fgPrimary)
                      .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                      .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
                      .wordBreak(WordBreak.BREAK_WORD)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                      .copyOption(CopyOptions.LocalDevice)
                  }
                  .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 112)
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .justifyContent(alignmentToFlexAlign(this.colAlignAt(cIdx)))
                  .alignItems(VerticalAlign.Top)
                },
                (cIdx: number): string => `th_${cIdx}`
              )
            }
            .constraintSize({ minWidth: '100%' })
            .alignItems(VerticalAlign.Top)
            .backgroundColor(ORBIT_COLOR.subtleSurface)
            .border({
              width: { bottom: this.effectiveRowModels.length > 0 ? 1 : 0 },
              color: ORBIT_COLOR.borderDefault
            })
          }

          Column() {
            ForEach(
              this.effectiveRowModels,
              (rowModel: OrbitTableRowModel, rIdx: number) => {
                MarkdownTableRowView({
                  rowModel: rowModel,
                  rowIndex: rIdx,
                  totalRows: this.effectiveRowModels.length,
                  colIndices: this.colIndices,
                  colWidths: this.colWidths,
                  alignments: this.alignments,
                  hostId: this.hostId,
                  cwd: this.cwd
                })
              },
              (rowModel: OrbitTableRowModel, rIdx: number): string => `${rowModel.rowKey}_${rIdx}`
            )
          }
          .constraintSize({ minWidth: '100%' })
          .alignItems(HorizontalAlign.Start)
        }
        .constraintSize({ minWidth: '100%' })
        .alignItems(HorizontalAlign.Start)
      }
      .align(Alignment.TopStart)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        if (typeof newArea.width === 'number' && Number.isFinite(newArea.width) && newArea.width > 0) {
          if (Math.abs(newArea.width - this.viewportWidthVp) >= 1) {
            this.viewportWidthVp = newArea.width;
          }
        }
      })
      .onTouch((event: TouchEvent): void => {
        handleOrbitHorizontalScrollTouch(event, this.tableHScroller);
      })
      .onWillScroll(
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
          handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.tableHScroller);
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        handleOrbitHorizontalDidScroll(xOffset, scrollState);
      })
      .width('100%')
    }
    .width('100%')
    .borderRadius(OrbitTokens.RADIUS_MD)
    .border({
      width: OrbitTokens.HAIRLINE,
      color: ORBIT_COLOR.hairline
    })
    .clip(true)
  }
}

/**
 * 120Hz `Repeat`-recyclable syntax-highlighted code block backed by a single cached `StyledString`
 * + `TextController` (1 `Text` node instead of 1,000+ `Span` nodes in `ForEach`).
 */
@ComponentV2
export struct CodeHighlightBox {
  @Param blockId: string = '';
  @Param language: string = '';
  @Param rawCode: string = '';
  @Param rawCodeLines: string[] = [];
  @Param lines: HighlightedLineDto[] = [];
  @Param contentKey: string = '';
  @Param blockVersion: number = 0;
  @Param embedded: boolean = false;
  @Param showLineNumbersOverride: number = -1; // -1 = self-managed, 0 = hidden, 1 = shown

  @Local showLineNumbers: boolean = true;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly textController: TextController = new TextController();
  private readonly codeHScroller: Scroller = new Scroller();
  private lastAppliedSig: string = '';
  private lastAppliedRawCode: string = '';
  private lastAppliedLines: HighlightedLineDto[] | null = null;
  private lastAppliedRawCodeLines: string[] | null = null;
  private isTextAttached: boolean = false;

  @Monitor('blockId')
  onBlockIdChanged(_mon: IMonitor): void {
    if (!this.showLineNumbers) {
      this.showLineNumbers = true;
    }
    try {
      this.codeHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Ignore when scroller is detached during recycle.
    }
    if (this.isTextAttached) {
      this.applyCodeStyledString(false);
    }
  }

  @Monitor(
    'contentKey',
    'blockVersion',
    'language',
    'rawCode',
    'rawCodeLines',
    'lines',
    'showLineNumbers',
    'showLineNumbersOverride',
    'store.palette'
  )
  onCodeInputChanged(_mon: IMonitor): void {
    if (this.isTextAttached) {
      this.applyCodeStyledString(false);
    }
  }

  @Computed
  get normalizedLanguage(): ResourceStr {
    const trimmed = this.language.trim();
    return trimmed.length > 0 ? trimmed : $r('app.string.code_block_plain_text');
  }

  @Computed
  get effectiveShowLineNumbers(): boolean {
    return this.showLineNumbersOverride >= 0
      ? this.showLineNumbersOverride > 0
      : this.showLineNumbers;
  }

  @Computed
  get displayedLineCount(): number {
    if (this.lines.length > 0) {
      return this.lines.length;
    }
    if (this.rawCodeLines.length > 0) {
      return this.rawCodeLines.length;
    }
    if (this.rawCode.length === 0) {
      return 0;
    }
    let count = 1;
    for (let i = 0; i < this.rawCode.length; i++) {
      if (this.rawCode.charCodeAt(i) === 10) {
        count += 1;
      }
    }
    return count;
  }

  private applyCodeStyledString(force: boolean): void {
    const isDark = this.store.palette.isDark;
    const showNums = this.effectiveShowLineNumbers;
    const modeSuffix = `${isDark ? 1 : 0}|${showNums ? 1 : 0}`;
    let effectiveKey = '';
    let canCache = true;
    if (this.contentKey.length > 0) {
      effectiveKey = this.contentKey;
      const sig = `k:${effectiveKey}|${modeSuffix}`;
      if (!force && sig === this.lastAppliedSig) {
        return;
      }
      this.lastAppliedSig = sig;
    } else {
      const sameRefs =
        this.rawCode === this.lastAppliedRawCode &&
        this.lines === this.lastAppliedLines &&
        this.rawCodeLines === this.lastAppliedRawCodeLines;
      const refSig = `u:${this.language}|${this.blockVersion}|${modeSuffix}`;
      if (!force && sameRefs && refSig === this.lastAppliedSig) {
        return;
      }
      if (this.rawCode.length <= UNKEYED_CODE_CACHE_MAX_CHARS) {
        effectiveKey = computeCodeContentFingerprint(
          this.language,
          this.rawCode,
          this.rawCodeLines,
          this.lines
        );
      } else {
        canCache = false;
      }
      this.lastAppliedSig = refSig;
      this.lastAppliedRawCode = this.rawCode;
      this.lastAppliedLines = this.lines;
      this.lastAppliedRawCodeLines = this.rawCodeLines;
    }

    const useRawLines = this.lines.length === 0 && this.rawCodeLines.length > 0;
    const useDirectRawCode = this.lines.length === 0 && this.rawCodeLines.length === 0;
    const styled = buildOrGetCodeStyledString(
      effectiveKey,
      this.lines,
      useRawLines ? this.rawCodeLines : [],
      isDark,
      showNums,
      useDirectRawCode ? this.rawCode : '',
      canCache
    );
    try {
      this.textController.setStyledString(styled);
    } catch (_err) {
      // Re-applied cleanly in `Text.onAppear`.
    }
  }

  build() {
    Column() {
      if (!this.embedded) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Text(this.normalizedLanguage)
              .fontSize(OrbitTokens.FONT_META)
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .fontWeight(FontWeight.Medium)
              .fontColor(ORBIT_COLOR.fgMuted)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)

            if (this.displayedLineCount >= 8) {
              Text($r('app.string.code_block_line_count', this.displayedLineCount))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .flexShrink(0)
            }
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.list_number'))
              .fontSize(16)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.effectiveShowLineNumbers
                  ? ORBIT_COLOR.fgPrimary
                  : ORBIT_COLOR.fgMuted
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(
            this.effectiveShowLineNumbers ? ORBIT_COLOR.subtleSurface : Color.Transparent
          )
          .accessibilitySelected(this.effectiveShowLineNumbers)
          .accessibilityText(
            this.effectiveShowLineNumbers
              ? $r('app.string.a11y_hide_line_numbers')
              : $r('app.string.a11y_show_line_numbers')
          )
          .onClick((): void => {
            this.showLineNumbers = !this.showLineNumbers;
            this.store.triggerHapticPreset('selection');
          })

          OrbitCopyIconButton({
            content: this.rawCode,
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
        }
        .width('100%')
        .constraintSize({ minHeight: 44 })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_XS,
          top: OrbitTokens.SPACE_MICRO,
          bottom: OrbitTokens.SPACE_MICRO
        })
        .alignItems(VerticalAlign.Center)
        .border({
          width: { bottom: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })
      }

      Scroll(this.codeHScroller) {
        Column() {
          Text(undefined, { controller: this.textController })
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
            .copyOption(CopyOptions.LocalDevice)
            .onAppear((): void => {
              this.isTextAttached = true;
              this.applyCodeStyledString(false);
            })
            .onDisAppear((): void => {
              this.isTextAttached = false;
              this.lastAppliedSig = '';
              this.lastAppliedRawCode = '';
              this.lastAppliedLines = null;
              this.lastAppliedRawCodeLines = null;
            })
        }
        .alignItems(HorizontalAlign.Start)
        .padding(OrbitTokens.SPACE_MD)
      }
      .align(Alignment.TopStart)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
      .onTouch((event: TouchEvent): void => {
        handleOrbitHorizontalScrollTouch(event, this.codeHScroller);
      })
      .onWillScroll(
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
          handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.codeHScroller);
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        handleOrbitHorizontalDidScroll(xOffset, scrollState);
      })
      .width('100%')
    }
    .width('100%')
    .backgroundColor(this.embedded ? Color.Transparent : ORBIT_COLOR.code)
    .borderRadius(this.embedded ? 0 : OrbitTokens.RADIUS_MD)
    .border(
      this.embedded
        ? { width: 0 }
        : {
            width: OrbitTokens.HAIRLINE,
            color: ORBIT_COLOR.hairline
          }
    )
    .clip(!this.embedded)
  }
}

/**
 * Reusable standalone MathBlock card (shared between flattened `StreamStage` rows and `RichMarkdownView`).
 */
@ComponentV2
export struct OrbitMathBlockCard {
  @Param @Require block: OrbitRichBlockModel;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly mathHScroller: Scroller = new Scroller();
  private lastBlockKey: string = '';

  aboutToAppear(): void {
    this.lastBlockKey = this.block.blockKey;
  }

  @Monitor('block')
  onMathBlockChanged(_mon: IMonitor): void {
    const nextKey = this.block.blockKey;
    if (nextKey !== this.lastBlockKey) {
      this.lastBlockKey = nextKey;
      try {
        this.mathHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
      } catch (_err) {
        // Ignore when scroller is detached during recycle.
      }
    }
  }

  build() {
    if (this.block.mathUnicode.length > 0) {
      Column() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.math_block_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          Blank()
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 4 }) {
              Text($r('app.string.action_expand'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
              SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
                .fontSize(12)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.accentPrimary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .backgroundColor(ORBIT_COLOR.subtleSurface)
          .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
          .onClick((): void => {
            this.store.triggerHapticPreset('selection');
            this.store.openMathLightbox(
              this.block.mathTex.length > 0 ? this.block.mathTex : this.block.plainText,
              this.block.mathMl,
              this.store.palette.isDark
            );
          })
        }
        .width('100%')
        .constraintSize({ minHeight: 44 })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_XS,
          top: OrbitTokens.SPACE_MICRO,
          bottom: OrbitTokens.SPACE_MICRO
        })
        .alignItems(VerticalAlign.Center)
        .border({
          width: { bottom: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })

        Scroll(this.mathHScroller) {
          Text(this.block.mathUnicode)
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
            .fontFeature('"tnum" 1')
            .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
            .padding(OrbitTokens.SPACE_MD)
            .copyOption(CopyOptions.LocalDevice)
        }
        .align(Alignment.TopStart)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
        .onTouch((event: TouchEvent): void => {
          handleOrbitHorizontalScrollTouch(event, this.mathHScroller);
        })
        .onWillScroll(
          (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
            handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.mathHScroller);
          }
        )
        .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
          handleOrbitHorizontalDidScroll(xOffset, scrollState);
        })
        .width('100%')
      }
      .width('100%')
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .clip(true)
      .alignItems(HorizontalAlign.Start)
    } else {
      Button({ type: ButtonType.Normal, stateEffect: true }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Text($r('app.string.math_block_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Bold))
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .backgroundColor(ORBIT_COLOR.accentPrimarySoft)
            .borderRadius(999)

          Text(
            this.block.mathTex.length > 0
              ? this.block.mathTex
              : $r('app.string.math_complex_formula')
          )
            .fontSize(OrbitTokens.FONT_META)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontWeight(FontWeight.Normal)
            .fontColor(ORBIT_COLOR.fgSecondary)
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.accentPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.store.openMathLightbox(
          this.block.mathTex.length > 0 ? this.block.mathTex : this.block.plainText,
          this.block.mathMl,
          this.store.palette.isDark
        );
      })
    }
  }
}

/**
 * Pure core-driven rich Markdown renderer used by modal sheets, agent cards, and subagent views.
 * Main `StreamStage` flattens blocks directly into virtualized `ListItem` rows while sharing
 * the exact same `OrbitPlainQuotableText`, `OrbitQuotableSpanText`, `CodeHighlightBox`,
 * `MarkdownTableBox`, `OrbitMathBlockCard`, and `DiagramBlockView` primitives.
 */
@ComponentV2
export struct RichMarkdownView {
  @Param modelBlocks: OrbitRichBlockModel[] = [];
  @Param blocks: RichBlockDto[] = [];
  @Param fallbackText: string = '';
  @Param turnIndex: number = 0;
  @Param hostId: string = '';
  @Param cwd: string = '';

  @Local private convertedDtoBlocks: OrbitRichBlockModel[] = [];

  aboutToAppear(): void {
    this.rebuildDtoBlocksIfNeeded();
  }

  @Monitor('blocks')
  onDtoBlocksChanged(_mon: IMonitor): void {
    this.rebuildDtoBlocksIfNeeded();
  }

  private rebuildDtoBlocksIfNeeded(): void {
    if (this.modelBlocks.length > 0 || this.blocks.length === 0) {
      if (this.convertedDtoBlocks.length > 0) {
        this.convertedDtoBlocks = [];
      }
      return;
    }
    const next: OrbitRichBlockModel[] = [];
    for (let i = 0; i < this.blocks.length; i++) {
      next.push(new OrbitRichBlockModel(deriveRichBlockKey(this.blocks[i], i), this.blocks[i]));
    }
    this.convertedDtoBlocks = next;
  }

  @Computed
  get activeBlocks(): OrbitRichBlockModel[] {
    return this.modelBlocks.length > 0 ? this.modelBlocks : this.convertedDtoBlocks;
  }

  @Builder
  private renderInlineBlockContent(
    blk: OrbitRichBlockModel,
    colorKind: InlineDefaultColorKind,
    headingLevel: number
  ) {
    if (blk.isPlainSingleSpan) {
      OrbitPlainQuotableText({
        text: blk.renderedPlainText,
        colorKind: colorKind,
        headingLevel: headingLevel,
        turnIndex: this.turnIndex
      })
    } else {
      OrbitQuotableSpanText({
        spans: blk.spans,
        contentKey: blk.contentSig,
        blockVersion: blk.blockVersion,
        renderedPlainText: blk.renderedPlainText,
        quoteMappings: blk.renderedQuoteMappings,
        colorKind: colorKind,
        headingLevel: headingLevel,
        turnIndex: this.turnIndex,
        hostId: this.hostId,
        cwd: this.cwd
      })
    }
  }

  build() {
    Column({ space: 0 }) {
      if (this.activeBlocks.length > 0) {
        ForEach(
          this.activeBlocks,
          (blk: OrbitRichBlockModel, idx: number) => {
            if (blk.kind === 'heading') {
              Column() {
                this.renderInlineBlockContent(blk, 'primary', blk.level > 0 ? blk.level : 2)
              }
              .width('100%')
              .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'paragraph') {
              Column() {
                this.renderInlineBlockContent(blk, 'primary', 0)
              }
              .width('100%')
              .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'list_item') {
              if (blk.checked !== null) {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  SymbolGlyph(
                    blk.checked === true
                      ? $r('sys.symbol.checkmark_square_fill')
                      : $r('sys.symbol.square')
                  )
                    .fontSize(16)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([
                      blk.checked === true
                        ? ORBIT_COLOR.statusDirect
                        : ORBIT_COLOR.fgMuted
                    ])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .accessibilityLevel('no')
                    .margin({ top: 4 })

                  Column() {
                    this.renderInlineBlockContent(blk, blk.checked === true ? 'muted' : 'primary', 0)
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
                .padding({ left: Math.min(4, Math.max(0, blk.depth)) * OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Top)
                .accessibilityChecked(blk.checked === true)
              } else if (blk.ordered) {
                Row({ space: 6 }) {
                  Text(`${blk.listIndex}.`)
                    .fontSize(OrbitTokens.FONT_BODY)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(ORBIT_COLOR.fgMuted)
                    .fontFeature('"tnum" 1')
                    .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                    .constraintSize({ minWidth: 18 })
                    .textAlign(TextAlign.End)
                    .flexShrink(0)

                  Column() {
                    this.renderInlineBlockContent(blk, 'primary', 0)
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
                .padding({ left: Math.min(4, Math.max(0, blk.depth)) * OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Top)
              } else {
                Row({ space: 6 }) {
                  Text('•') // i18n-ignore
                    .fontSize(OrbitTokens.FONT_BODY)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(ORBIT_COLOR.fgMuted)
                    .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                    .width(12)
                    .textAlign(TextAlign.Center)
                    .flexShrink(0)
                    .accessibilityLevel('no')

                  Column() {
                    this.renderInlineBlockContent(blk, 'primary', 0)
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
                .padding({ left: Math.min(4, Math.max(0, blk.depth)) * OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Top)
              }
            } else if (blk.kind === 'block_quote') {
              Row() {
                this.renderInlineBlockContent(blk, 'secondary', 0)
              }
              .width('100%')
              .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
              .padding({ left: OrbitTokens.SPACE_MD, top: 2, bottom: 2 })
              .border({
                width: { left: 2.5 },
                color: ORBIT_COLOR.borderStrong
              })
            } else if (blk.kind === 'code_block') {
              if (blk.diagramKind.length > 0) {
                DiagramBlockView({
                  diagramKind: blk.diagramKind,
                  diagramLanguage: blk.language,
                  diagramSource: blk.rawCode,
                  diagramRawCodeLines: blk.rawCodeLines,
                  diagramLines: blk.codeLines,
                  diagramContentKey: blk.contentSig,
                  diagramBlockId: blk.blockKey
                })
                  .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
              } else {
                CodeHighlightBox({
                  blockId: blk.blockKey,
                  language: blk.language,
                  rawCode: blk.rawCode,
                  rawCodeLines: blk.rawCodeLines,
                  lines: blk.codeLines,
                  contentKey: blk.contentSig,
                  blockVersion: blk.blockVersion
                })
                  .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
              }
            } else if (blk.kind === 'table') {
              MarkdownTableBox({
                blockId: blk.blockKey,
                headers: blk.tableHeaderTexts,
                rows: blk.tableRowTexts,
                rowModels: blk.tableRowModels,
                contentVersion: blk.tableContentVersion,
                alignments: blk.tableAlignments,
                hostId: this.hostId,
                cwd: this.cwd
              })
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'math_block') {
              OrbitMathBlockCard({ block: blk })
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'horizontal_rule') {
              Divider()
                .color(ORBIT_COLOR.hairline)
                .strokeWidth(OrbitTokens.HAIRLINE)
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx), bottom: OrbitTokens.SPACE_XS })
            }
          },
          (blk: OrbitRichBlockModel): string => blk.blockKey
        )
      } else if (this.fallbackText.trim().length > 0) {
        OrbitPlainQuotableText({
          text: this.fallbackText,
          colorKind: 'primary',
          headingLevel: 0,
          turnIndex: this.turnIndex
        })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
