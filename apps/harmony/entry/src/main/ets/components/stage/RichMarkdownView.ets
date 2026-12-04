import { common } from '@kit.AbilityKit';
import { LengthMetrics } from '@kit.ArkUI';
import {
  HighlightedLineDto,
  InlineSpanDto,
  RichBlockDto,
  nonBlankPath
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
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitIcon } from '../common/OrbitCommonControls';
import { DiagramBlockView } from './DiagramBlockView';
import {
  InlineDefaultColorKind,
  buildOrGetCodeStyledString,
  buildOrGetInlineStyledString
} from './OrbitStyledTextCache';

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
  const effectiveCwd = nonBlankPath(cwdOverride).length > 0
    ? nonBlankPath(cwdOverride)
    : nonBlankPath(store.activeCwd);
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
      (tex: string, mathMl: string) => {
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
    return cIdx < this.rowModel.cellSpans.length ? this.rowModel.cellSpans[cIdx] : [];
  }

  private cellHasLink(cIdx: number): boolean {
    const spans = this.cellSpansAt(cIdx);
    for (let i = 0; i < spans.length; i++) {
      if (spans[i].link_url !== null && spans[i].link_url!.length > 0) {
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
            if (this.cellHasLink(cIdx)) {
              Text() {
                ForEach(
                  this.cellSpansAt(cIdx),
                  (sp: InlineSpanDto) => {
                    if (sp.link_url !== null && sp.link_url.length > 0) {
                      Span(sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(ORBIT_COLOR.fgPrimary)
                        .fontFamily(sp.inline_code ? OrbitTokens.FAMILY_MONO : undefined)
                        .decoration({
                          type: TextDecorationType.Underline,
                          color: ORBIT_COLOR.fgPrimary
                        })
                        .onClick(() => {
                          if (sp.link_url !== null) {
                            openStageMarkdownLink(
                              this.store,
                              this.getUIContext().getHostContext(),
                              sp.link_url,
                              this.hostId,
                              this.cwd
                            );
                          }
                        })
                    } else {
                      Span(sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(sp.bold ? FontWeight.Medium : FontWeight.Normal)
                        .fontColor(ORBIT_COLOR.fgPrimary)
                        .fontFamily(sp.inline_code ? OrbitTokens.FAMILY_MONO : undefined)
                    }
                  },
                  (sp: InlineSpanDto, sIdx: number): string =>
                    `tc_${cIdx}_${sIdx}_${sp.text.length}_${sp.link_url ?? ''}`
                )
              }
              .lineHeight(OrbitTokens.LINE_HEIGHT_META)
              .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
            } else {
              Text(cIdx < this.rowModel.cells.length ? this.rowModel.cells[cIdx] : '')
                .attributeModifier(
                  orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Normal)
                )
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
            }
          }
          .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 112)
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .border({
            width: {
              right: cIdx < this.colIndices.length - 1 ? OrbitTokens.HAIRLINE : 0
            },
            color: ORBIT_COLOR.hairline
          })
          .justifyContent(alignmentToFlexAlign(this.colAlignAt(cIdx)))
          .alignItems(VerticalAlign.Top)
        },
        (cIdx: number): string => `td_${cIdx}`
      )
    }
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
  @Param headers: string[] = [];
  @Param rows: string[][] = [];
  @Param rowModels: OrbitTableRowModel[] = [];
  @Param contentVersion: number = 0;
  @Param alignments: string[] = [];
  @Param hostId: string = '';
  @Param cwd: string = '';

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
    for (let c = 0; c < this.colCount; c++) {
      let maxChars = c < this.headers.length ? this.headers[c].length : 4;
      for (let r = 0; r < rows.length; r++) {
        if (c < rows[r].cells.length && rows[r].cells[c].length > maxChars) {
          maxChars = rows[r].cells[c].length;
        }
      }
      const rawVp = Math.ceil((maxChars * 7.8 + 28) / 4) * 4;
      widths.push(Math.min(264, Math.max(96, rawVp)));
    }
    return widths;
  }

  @Computed
  get copyableTsv(): string {
    const lines: string[] = [];
    if (this.headers.length > 0) {
      lines.push(this.headers.join('\t'));
    }
    const rows = this.effectiveRowModels;
    for (let r = 0; r < rows.length; r++) {
      lines.push(rows[r].cells.join('\t'));
    }
    return lines.join('\n');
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
      Scroll() {
        Column() {
          if (this.headers.length > 0) {
            Row() {
              ForEach(
                this.colIndices,
                (cIdx: number) => {
                  Row() {
                    Text(cIdx < this.headers.length ? this.headers[cIdx] : '')
                      .attributeModifier(
                        orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Bold)
                      )
                      .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                      .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
                  }
                  .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 112)
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .border({
                    width: {
                      right: cIdx < this.colCount - 1 ? OrbitTokens.HAIRLINE : 0
                    },
                    color: ORBIT_COLOR.hairline
                  })
                  .justifyContent(alignmentToFlexAlign(this.colAlignAt(cIdx)))
                  .alignItems(VerticalAlign.Center)
                },
                (cIdx: number): string => `th_${cIdx}`
              )
            }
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
          .alignItems(HorizontalAlign.Start)
        }
        .alignItems(HorizontalAlign.Start)
      }
      .align(Alignment.TopStart)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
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

  @Local showLineNumbers: boolean = true;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly textController: TextController = new TextController();
  private lastAppliedSig: string = '';
  private isTextAttached: boolean = false;

  @Monitor('blockId')
  onBlockIdChanged(_mon: IMonitor): void {
    if (!this.showLineNumbers) {
      this.showLineNumbers = true;
    }
    if (this.isTextAttached) {
      this.applyCodeStyledString(false);
    }
  }

  @Monitor('contentKey', 'blockVersion', 'rawCode', 'lines', 'showLineNumbers', 'store.palette')
  onCodeInputChanged(_mon: IMonitor): void {
    if (this.isTextAttached) {
      this.applyCodeStyledString(false);
    }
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
    const effectiveKey = this.contentKey.length > 0
      ? this.contentKey
      : `${this.language}:${this.rawCode.length}:${this.lines.length}:${this.blockVersion}`;
    const sig = `${effectiveKey}|${isDark ? 1 : 0}|${this.showLineNumbers ? 1 : 0}`;
    if (!force && sig === this.lastAppliedSig) {
      return;
    }
    this.lastAppliedSig = sig;
    const rawLines = this.lines.length > 0
      ? []
      : (this.rawCodeLines.length > 0
          ? this.rawCodeLines
          : (this.rawCode.length > 0 ? this.rawCode.split('\n') : []));
    const styled = buildOrGetCodeStyledString(
      this.contentKey,
      this.lines,
      rawLines,
      isDark,
      this.showLineNumbers
    );
    try {
      this.textController.setStyledString(styled);
    } catch (_err) {
      // Re-applied cleanly in `Text.onAppear`.
    }
  }

  build() {
    Column() {
      Row({ space: OrbitTokens.SPACE_XS }) {
        Text(this.language.trim().length > 0 ? this.language.trim() : 'text')
          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted, FontWeight.Medium))

        if (this.displayedLineCount >= 8) {
          Text($r('app.string.code_block_line_count', this.displayedLineCount))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        }

        Blank()

        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Text('#')
            .attributeModifier(
              orbitTextMono(
                this.showLineNumbers
                  ? ORBIT_COLOR.fgPrimary
                  : ORBIT_COLOR.fgMuted,
                FontWeight.Medium
              )
            )
        }
        .width(OrbitTokens.CONTROL_PILL_MD)
        .height(OrbitTokens.CONTROL_PILL_MD)
        .borderRadius(OrbitTokens.RADIUS_XS)
        .backgroundColor(
          this.showLineNumbers ? ORBIT_COLOR.subtleSurface : Color.Transparent
        )
        .accessibilityText(
          this.showLineNumbers
            ? $r('app.string.a11y_hide_line_numbers')
            : $r('app.string.a11y_show_line_numbers')
        )
        .onClick(() => {
          this.showLineNumbers = !this.showLineNumbers;
          this.store.triggerHapticPreset('selection');
        })

        OrbitCopyIconButton({
          content: this.rawCode,
          accessibilityLabel: $r('app.string.action_copy'),
          buttonSize: OrbitTokens.CONTROL_PILL_MD
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_XS })
      .alignItems(VerticalAlign.Center)
      .border({
        width: { bottom: OrbitTokens.HAIRLINE },
        color: ORBIT_COLOR.hairline
      })

      Scroll() {
        Column() {
          Text(undefined, { controller: this.textController })
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
            .copyOption(CopyOptions.LocalDevice)
            .onAppear(() => {
              this.isTextAttached = true;
              this.applyCodeStyledString(false);
            })
            .onDisAppear(() => {
              this.isTextAttached = false;
              this.lastAppliedSig = '';
            })
        }
        .alignItems(HorizontalAlign.Start)
        .padding(OrbitTokens.SPACE_MD)
      }
      .align(Alignment.TopStart)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .width('100%')
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.code)
    .borderRadius(OrbitTokens.RADIUS_MD)
    .border({
      width: OrbitTokens.HAIRLINE,
      color: ORBIT_COLOR.hairline
    })
    .clip(true)
  }
}

/**
 * Reusable standalone MathBlock card (shared between flattened `StreamStage` rows and `RichMarkdownView`).
 */
@ComponentV2
export struct OrbitMathBlockCard {
  @Param @Require block: OrbitRichBlockModel;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    if (this.block.mathUnicode.length > 0) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.math_block_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          Blank()
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 4 }) {
              Text($r('app.string.action_expand'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
              OrbitIcon({
                icon: $r('app.media.ic_lucide_maximize_2'),
                iconSize: 11,
                iconColor: ORBIT_COLOR.accentPrimary
              })
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
          .backgroundColor(ORBIT_COLOR.subtleSurface)
          .onClick(() => {
            this.store.openMathLightbox(
              this.block.mathTex.length > 0 ? this.block.mathTex : this.block.plainText,
              this.block.mathMl,
              this.store.palette.isDark
            );
          })
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)

        Scroll() {
          Text(this.block.mathUnicode)
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
            .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: OrbitTokens.SPACE_MD })
            .copyOption(CopyOptions.LocalDevice)
        }
        .align(Alignment.TopStart)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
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
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          OrbitIcon({
            icon: $r('app.media.ic_lucide_maximize_2'),
            iconSize: 13,
            iconColor: ORBIT_COLOR.accentPrimary
          })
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
      .onClick(() => {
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
                  OrbitIcon({
                    icon: blk.checked === true
                      ? $r('app.media.ic_lucide_square_check')
                      : $r('app.media.ic_lucide_square'),
                    iconSize: 15,
                    iconColor: blk.checked === true
                      ? ORBIT_COLOR.statusDirect
                      : ORBIT_COLOR.fgMuted
                  })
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
              } else if (blk.ordered) {
                Row({ space: 6 }) {
                  Text(`${blk.listIndex}.`)
                    .fontSize(OrbitTokens.FONT_BODY)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(ORBIT_COLOR.fgMuted)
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
                  diagramContentKey: blk.contentSig
                })
                  .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
              } else {
                CodeHighlightBox({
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
