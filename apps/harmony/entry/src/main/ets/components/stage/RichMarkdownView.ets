import { common } from '@kit.AbilityKit';
import { LengthMetrics, UIContext } from '@kit.ArkUI';
import {
  HighlightedLineDto,
  HighlightedTokenDto,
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
  extractQuotedSourceText,
  resolveInlineMathCapsulePiece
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
import { buildTableLightboxHtml } from './OrbitLightboxHtml';
import {
  InlineDefaultColorKind,
  buildOrGetCodeStyledString,
  buildOrGetInlineStyledString,
  computeCodeContentFingerprint,
  stripInlineCodePadding
} from './OrbitStyledTextCache';

const EMPTY_INLINE_SPANS: InlineSpanDto[] = [];
const EMPTY_HEADER_SPANS: OrbitInlineSpanModel[][] = [];
const UNKEYED_CODE_CACHE_MAX_CHARS: number = 65536;
const CODE_COLLAPSE_THRESHOLD_LINES: number = 30;
const CODE_COLLAPSED_VISIBLE_LINES: number = 24;
const MAX_DISPLAY_CODE_LINE_CHARS: number = 4096;
const TABLE_MIN_COL_WIDTH_VP: number = 60;
const TABLE_MAX_COL_WIDTH_VP: number = 264;
const TABLE_FALLBACK_VIEWPORT_WIDTH_VP: number = 390;
let latestStageHostContext: common.Context | undefined = undefined;

function recordStageHostContext(uiContext: UIContext): void {
  try {
    const ctx = uiContext.getHostContext();
    if (ctx !== undefined) {
      latestStageHostContext = ctx;
    }
  } catch (_err) {
    // Ignore when detached during recycle.
  }
}

export function clearStageHostContext(ctx?: common.Context): void {
  if (ctx === undefined || latestStageHostContext === ctx) {
    latestStageHostContext = undefined;
  }
}

function stripSyntheticInlinePadding(text: string): string {
  return stripInlineCodePadding(text);
}

function dispatchCachedMarkdownLink(
  href: string,
  hostId: string,
  cwd: string,
  baseFilePath: string = ''
): void {
  const store = OrbitHarmonyStore.getInstance();
  openStageMarkdownLink(store, latestStageHostContext, href, hostId, cwd, baseFilePath);
}

function dispatchCachedMathLightbox(tex: string, mathMl: string): void {
  const store = OrbitHarmonyStore.getInstance();
  store.openMathLightbox(tex, mathMl, store.palette.isDark);
}

function resolveHeadingFontSize(level: number): number {
  if (level === 1) {
    return 18;
  }
  if (level === 2) {
    return OrbitTokens.FONT_SHEET_TITLE;
  }
  if (level === 3) {
    return 14.5;
  }
  return OrbitTokens.FONT_BODY;
}

function resolveHeadingLineHeight(level: number): number {
  if (level === 1) {
    return 26;
  }
  if (level === 2) {
    return OrbitTokens.LINE_HEIGHT_HEADING;
  }
  if (level >= 3) {
    return OrbitTokens.LINE_HEIGHT_HEADING_SM;
  }
  return OrbitTokens.LINE_HEIGHT_PROSE;
}

function resolveHeadingFontWeight(level: number): FontWeight {
  if (level >= 1 && level <= 3) {
    return FontWeight.Bold;
  }
  if (level > 3) {
    return FontWeight.Medium;
  }
  return FontWeight.Normal;
}

function estimateDisplayUnits(text: string): number {
  let units: number = 0;
  for (let i = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if (
      (code >= 0x200B && code <= 0x200D) ||
      code === 0xFE0E ||
      code === 0xFE0F ||
      code === 0xFEFF ||
      code === 0x2009 ||
      code === 0x202F
    ) {
      continue;
    }
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
      const next: number = text.charCodeAt(i + 1);
      if (next >= 0xDC00 && next <= 0xDFFF) {
        units += 1.8;
        i += 1;
        continue;
      }
    }
    if ((code >= 0x2600 && code <= 0x27BF) || code >= 0x2E80) {
      units += 1.7;
    } else {
      units += 1.0;
    }
  }
  return units;
}

function computeInitialTableViewportWidthVp(windowWidthVp: number): number {
  const safeWidth: number = Number.isFinite(windowWidthVp) && windowWidthVp > 0
    ? windowWidthVp
    : TABLE_FALLBACK_VIEWPORT_WIDTH_VP;
  return Math.min(
    OrbitTokens.STAGE_MAX_READING_WIDTH,
    Math.max(280, Math.floor(safeWidth - OrbitTokens.SPACE_LG * 2))
  );
}

function resolveClampedTableFontScale(uiContext: UIContext): number {
  try {
    const rawCtx = uiContext.getHostContext();
    if (rawCtx !== undefined) {
      const uiAbilityCtx = rawCtx as common.UIAbilityContext;
      const rawScale = uiAbilityCtx.config?.fontSizeScale;
      if (rawScale !== undefined && Number.isFinite(rawScale) && rawScale > 0) {
        return Math.max(1.0, Math.min(1.6, rawScale));
      }
    }
  } catch (_err) {
    // Fall back cleanly when host context is detached.
  }
  return 1.0;
}

function isInlineMathDto(sp: InlineSpanDto): boolean {
  return (
    (sp.math_ml !== undefined && sp.math_ml !== null && sp.math_ml.length > 0) ||
    (sp.math_unicode !== undefined && sp.math_unicode !== null && sp.math_unicode.length > 0) ||
    sp.math_complex === true
  );
}

function isInlineMathModel(sp: OrbitInlineSpanModel): boolean {
  return sp.mathMl.length > 0 || sp.mathUnicode.length > 0 || sp.mathComplex;
}

function resolveInlineMathDtoDisplayText(sp: InlineSpanDto): string {
  if (sp.math_unicode !== undefined && sp.math_unicode !== null && sp.math_unicode.length > 0) {
    return sp.math_unicode;
  }
  return sp.text;
}

function resolveInlineMathModelDisplayText(sp: OrbitInlineSpanModel): string {
  return sp.mathUnicode.length > 0 ? sp.mathUnicode : sp.text;
}

function resolveInlineMathModelCapsuleText(sp: OrbitInlineSpanModel): string {
  return sp.mathCapsulePiece.length > 0 ? sp.mathCapsulePiece : resolveInlineMathCapsulePiece();
}

function hashTableSpanKey(cIdx: number, sIdx: number, sp: InlineSpanDto): string {
  let h = 2166136261;
  for (let i = 0; i < sp.text.length; i++) {
    h = Math.imul((h ^ sp.text.charCodeAt(i)) >>> 0, 16777619) >>> 0;
  }
  const hasMathMl = sp.math_ml !== undefined && sp.math_ml !== null && sp.math_ml.length > 0;
  const mathUni = sp.math_unicode ?? '';
  const flags =
    (sp.bold ? 1 : 0) |
    (sp.italic ? 2 : 0) |
    (sp.strikethrough ? 4 : 0) |
    (sp.inline_code ? 8 : 0) |
    (sp.math_complex === true ? 16 : 0) |
    (hasMathMl ? 32 : 0);
  return `tc_${cIdx}_${sIdx}_${flags}_${sp.text.length}_${mathUni.length}_${h.toString(36)}_${sp.link_url ?? ''}`;
}

function hashTableHeaderSpanKey(cIdx: number, sIdx: number, sp: OrbitInlineSpanModel): string {
  let h = 2166136261;
  for (let i = 0; i < sp.text.length; i++) {
    h = Math.imul((h ^ sp.text.charCodeAt(i)) >>> 0, 16777619) >>> 0;
  }
  const flags =
    (sp.bold ? 1 : 0) |
    (sp.italic ? 2 : 0) |
    (sp.strikethrough ? 4 : 0) |
    (sp.inlineCode ? 8 : 0) |
    (sp.mathComplex ? 16 : 0) |
    (sp.mathMl.length > 0 ? 32 : 0);
  return `thc_${cIdx}_${sIdx}_${flags}_${sp.text.length}_${sp.mathUnicode.length}_${h.toString(36)}_${sp.href}`;
}

function headerCellHasRichFormatting(spans: OrbitInlineSpanModel[]): boolean {
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    if (
      sp.href.length > 0 ||
      sp.italic ||
      sp.strikethrough ||
      sp.inlineCode ||
      isInlineMathModel(sp)
    ) {
      return true;
    }
  }
  return false;
}

function joinInlineSpanModelTexts(spans: OrbitInlineSpanModel[]): string {
  let out: string = '';
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    if (isInlineMathModel(sp) && !sp.mathComplex && sp.mathUnicode.length > 0) {
      out += sp.mathUnicode;
    } else {
      out += sp.text;
    }
  }
  return out;
}

export function extractRichHeaderSpans(cells: InlineSpanDto[][]): OrbitInlineSpanModel[][] {
  if (cells.length === 0) {
    return EMPTY_HEADER_SPANS;
  }
  let anyRich: boolean = false;
  for (let c = 0; c < cells.length && !anyRich; c++) {
    const spans = cells[c];
    for (let s = 0; s < spans.length; s++) {
      const sp = spans[s];
      if (
        (sp.link_url !== null && sp.link_url.length > 0) ||
        sp.italic ||
        sp.strikethrough ||
        sp.inline_code ||
        isInlineMathDto(sp)
      ) {
        anyRich = true;
        break;
      }
    }
  }
  if (!anyRich) {
    return EMPTY_HEADER_SPANS;
  }
  const out: OrbitInlineSpanModel[][] = [];
  for (let c = 0; c < cells.length; c++) {
    const dtoSpans = cells[c];
    const cellModels: OrbitInlineSpanModel[] = [];
    for (let s = 0; s < dtoSpans.length; s++) {
      cellModels.push(new OrbitInlineSpanModel(`th_${c}_${s}`, dtoSpans[s]));
    }
    out.push(cellModels);
  }
  return out;
}

function escapeMarkdownTableCell(raw: string): string {
  return stripSyntheticInlinePadding(raw)
    .replace(/\r\n|\r|\n/g, ' ')
    .replace(/\|/g, '\\|')
    .trim();
}

function buildMarkdownTableCopyText(
  headers: string[],
  headerSpans: OrbitInlineSpanModel[][],
  rows: OrbitTableRowModel[],
  alignments: string[],
  colCount: number
): string {
  if (colCount <= 0) {
    return '';
  }
  const lines: string[] = [];
  const headerCells: string[] = [];
  const sepCells: string[] = [];
  for (let c = 0; c < colCount; c++) {
    const rawHeader: string = c < headers.length && headers[c].length > 0
      ? headers[c]
      : (c < headerSpans.length ? joinInlineSpanModelTexts(headerSpans[c]) : '');
    headerCells.push(escapeMarkdownTableCell(rawHeader));
    const align: string = c < alignments.length ? alignments[c] : 'left';
    if (align === 'center') {
      sepCells.push(':---:');
    } else if (align === 'right') {
      sepCells.push('---:');
    } else {
      sepCells.push('---');
    }
  }
  lines.push(`| ${headerCells.join(' | ')} |`);
  lines.push(`| ${sepCells.join(' | ')} |`);
  for (let r = 0; r < rows.length; r++) {
    const rowCells: string[] = [];
    const srcCells = rows[r].cells;
    for (let c = 0; c < colCount; c++) {
      rowCells.push(c < srcCells.length ? escapeMarkdownTableCell(srcCells[c]) : '');
    }
    lines.push(`| ${rowCells.join(' | ')} |`);
  }
  return lines.join('\n');
}

interface OrbitCodePreparedHighlightedLines {
  lines: HighlightedLineDto[];
  truncatedLine: boolean;
}

interface OrbitCodePreparedRawLines {
  lines: string[];
  truncatedLine: boolean;
}

interface OrbitCodePreparedRawCode {
  text: string;
  truncatedLine: boolean;
}

function safeSliceCodePrefix(text: string, maxChars: number): string {
  if (maxChars <= 0) {
    return '';
  }
  if (text.length <= maxChars) {
    return text;
  }
  let cut: number = maxChars;
  const lastCode: number = text.charCodeAt(cut - 1);
  if (lastCode >= 0xD800 && lastCode <= 0xDBFF) {
    cut -= 1;
  }
  return text.substring(0, cut);
}

function truncateDisplayCodeLine(line: string, maxChars: number): string {
  if (line.length <= maxChars) {
    return line;
  }
  return `${safeSliceCodePrefix(line, maxChars)}…`;
}

function prepareHighlightedLinesForDisplay(
  lines: HighlightedLineDto[],
  lineLimit: number,
  maxLineChars: number
): OrbitCodePreparedHighlightedLines {
  const count: number = Math.min(lines.length, lineLimit);
  let needsRewrite: boolean = count < lines.length;
  let truncatedAny: boolean = false;
  for (let i = 0; i < count; i++) {
    const tokens = lines[i].tokens;
    let lineLen: number = 0;
    for (let t = 0; t < tokens.length; t++) {
      lineLen += tokens[t].text.length;
      if (lineLen > maxLineChars) {
        needsRewrite = true;
        truncatedAny = true;
        break;
      }
    }
    if (truncatedAny) {
      break;
    }
  }
  if (!needsRewrite) {
    return { lines: lines, truncatedLine: false };
  }
  const out: HighlightedLineDto[] = [];
  for (let i = 0; i < count; i++) {
    const ln = lines[i];
    const tokens = ln.tokens;
    let lineLen: number = 0;
    let lineTooLong: boolean = false;
    for (let t = 0; t < tokens.length; t++) {
      lineLen += tokens[t].text.length;
      if (lineLen > maxLineChars) {
        lineTooLong = true;
        break;
      }
    }
    if (!lineTooLong) {
      out.push(ln);
      continue;
    }
    truncatedAny = true;
    const clippedTokens: HighlightedTokenDto[] = [];
    let remaining: number = maxLineChars;
    for (let t = 0; t < tokens.length; t++) {
      const tok = tokens[t];
      if (tok.text.length <= remaining) {
        clippedTokens.push(tok);
        remaining -= tok.text.length;
      } else {
        const prefix: string = safeSliceCodePrefix(tok.text, remaining);
        clippedTokens.push({
          text: `${prefix}…`,
          fg_hex: tok.fg_hex,
          light_fg_hex: tok.light_fg_hex,
          bold: tok.bold,
          italic: tok.italic
        });
        break;
      }
    }
    out.push({
      line_number: ln.line_number,
      tokens: clippedTokens
    });
  }
  return { lines: out, truncatedLine: truncatedAny };
}

function prepareRawLinesForDisplay(
  rawLines: string[],
  lineLimit: number,
  maxLineChars: number
): OrbitCodePreparedRawLines {
  const count: number = Math.min(rawLines.length, lineLimit);
  let needsRewrite: boolean = count < rawLines.length;
  let truncatedAny: boolean = false;
  for (let i = 0; i < count; i++) {
    if (rawLines[i].length > maxLineChars) {
      needsRewrite = true;
      truncatedAny = true;
      break;
    }
  }
  if (!needsRewrite) {
    return { lines: rawLines, truncatedLine: false };
  }
  const out: string[] = [];
  for (let i = 0; i < count; i++) {
    const ln = rawLines[i];
    if (ln.length > maxLineChars) {
      truncatedAny = true;
      out.push(truncateDisplayCodeLine(ln, maxLineChars));
    } else {
      out.push(ln);
    }
  }
  return { lines: out, truncatedLine: truncatedAny };
}

function prepareRawCodeForDisplay(
  rawCode: string,
  lineLimit: number,
  maxLineChars: number
): OrbitCodePreparedRawCode {
  if (rawCode.length === 0) {
    return { text: '', truncatedLine: false };
  }
  let scanPos: number = 0;
  let scanLineIdx: number = 0;
  let needsRewrite: boolean = false;
  while (true) {
    const nlIdx: number = rawCode.indexOf('\n', scanPos);
    const end: number = nlIdx >= 0 ? nlIdx : rawCode.length;
    if (end - scanPos > maxLineChars) {
      needsRewrite = true;
      break;
    }
    scanLineIdx += 1;
    if (nlIdx < 0) {
      break;
    }
    if (scanLineIdx >= lineLimit) {
      needsRewrite = true;
      break;
    }
    scanPos = nlIdx + 1;
  }
  if (!needsRewrite) {
    return { text: rawCode, truncatedLine: false };
  }
  const outLines: string[] = [];
  let pos: number = 0;
  let lineIdx: number = 0;
  let truncatedAny: boolean = false;
  while (true) {
    const nlIdx: number = rawCode.indexOf('\n', pos);
    const end: number = nlIdx >= 0 ? nlIdx : rawCode.length;
    if (end - pos > maxLineChars) {
      truncatedAny = true;
      outLines.push(`${safeSliceCodePrefix(rawCode.substring(pos, end), maxLineChars)}…`);
    } else {
      outLines.push(rawCode.substring(pos, end));
    }
    lineIdx += 1;
    if (nlIdx < 0 || lineIdx >= lineLimit) {
      break;
    }
    pos = nlIdx + 1;
  }
  return { text: outLines.join('\n'), truncatedLine: truncatedAny };
}

function buildCodeGutterText(lines: HighlightedLineDto[], visibleCount: number): string {
  if (visibleCount <= 0) {
    return '';
  }
  const nums: string[] = [];
  if (lines.length > 0) {
    const count: number = Math.min(visibleCount, lines.length);
    for (let i = 0; i < count; i++) {
      const lineNo: number = lines[i].line_number > 0 ? lines[i].line_number : i + 1;
      nums.push(lineNo.toString());
    }
  } else {
    for (let i = 0; i < visibleCount; i++) {
      nums.push((i + 1).toString());
    }
  }
  return nums.join('\n');
}

function computeTotalCodeChars(
  rawCode: string,
  rawCodeLines: string[],
  lines: HighlightedLineDto[]
): number {
  if (rawCode.length > 0) {
    return rawCode.length;
  }
  let total: number = 0;
  if (rawCodeLines.length > 0) {
    for (let i = 0; i < rawCodeLines.length; i++) {
      total += rawCodeLines[i].length;
    }
    return total + Math.max(0, rawCodeLines.length - 1);
  }
  for (let i = 0; i < lines.length; i++) {
    const tokens = lines[i].tokens;
    for (let t = 0; t < tokens.length; t++) {
      total += tokens[t].text.length;
    }
  }
  return total + Math.max(0, lines.length - 1);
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
  @Param turnIndex: number = -1;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly textController: TextController = new TextController();

  private readonly quoteEditMenu: EditMenuOptions = {
    onCreateMenu: (menuItems: Array<TextMenuItem>): Array<TextMenuItem> => {
      const out: Array<TextMenuItem> = [];
      for (let i = 0; i < menuItems.length; i++) {
        out.push(menuItems[i]);
      }
      if (this.turnIndex >= 0) {
        out.push(QUOTE_TEXT_MENU_ITEM);
      }
      return out;
    },
    onMenuItemClick: (menuItem: TextMenuItem, textRange: TextRange): boolean => {
      if (this.turnIndex >= 0 && menuItem.id.equals(QUOTE_MENU_ITEM_ID)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const s = Math.max(0, Math.min(rawStart, rawEnd));
        const e = Math.min(this.text.length, Math.max(rawStart, rawEnd));
        const selected = (e > s ? this.text.substring(s, e) : this.text).trim();
        if (selected.length > 0) {
          this.store.quoteAssistantReplyIntoComposer(selected, this.turnIndex);
        }
        try {
          this.textController.closeSelectionMenu();
        } catch (_err) {
          // Ignore when controller is detached.
        }
        return true;
      }
      return false;
    }
  };

  build() {
    Text(this.text, { controller: this.textController })
      .width('100%')
      .fontSize(resolveHeadingFontSize(this.headingLevel))
      .fontWeight(resolveHeadingFontWeight(this.headingLevel))
      .fontColor(resolveInlineColor(this.colorKind))
      .lineHeight(resolveHeadingLineHeight(this.headingLevel))
      .letterSpacing(this.headingLevel === 1 ? -0.2 : (this.headingLevel === 2 ? -0.15 : 0.15))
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
  cwdOverride: string = '',
  baseFilePath: string = ''
): void {
  const target = parseStageLinkTarget(href);
  if (target === null) {
    return;
  }
  if (target.kind === 'anchor') {
    store.showToastResource($r('app.string.stage_anchor_not_supported'), false);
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
      cachedFiles,
      baseFilePath.length > 0 ? baseFilePath : undefined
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
    openExternalLinkSmart(
      hostContext,
      target.url,
      (url: string): void => {
        store.openExternalBrowserUrl(url);
      },
      'smart',
      (): void => {
        store.copyToClipboard(href, $r('app.string.stage_copied_link'));
      }
    )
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
  @Param turnIndex: number = -1;
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param baseFilePath: string = '';
  @Param isStreaming: boolean = false;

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
      if (this.turnIndex >= 0) {
        out.push(QUOTE_TEXT_MENU_ITEM);
      }
      return out;
    },
    onMenuItemClick: (menuItem: TextMenuItem, textRange: TextRange): boolean => {
      if (menuItem.id.equals(TextMenuItemId.COPY)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const s = Math.max(0, Math.min(rawStart, rawEnd));
        const e = Math.min(this.renderedPlainText.length, Math.max(rawStart, rawEnd));
        if (e > s) {
          const cleanSlice = stripSyntheticInlinePadding(this.renderedPlainText.substring(s, e));
          if (cleanSlice.length > 0) {
            this.store.copyToClipboard(cleanSlice);
            try {
              this.textController.closeSelectionMenu();
            } catch (_err) {
              // Ignore when controller is detached.
            }
            return true;
          }
        }
        return false;
      }
      if (this.turnIndex >= 0 && menuItem.id.equals(QUOTE_MENU_ITEM_ID)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const selected = stripSyntheticInlinePadding(
          extractQuotedSourceText(
            this.renderedPlainText,
            this.quoteMappings,
            rawStart,
            rawEnd
          )
        ).trim();
        if (selected.length > 0) {
          this.store.quoteAssistantReplyIntoComposer(selected, this.turnIndex);
        }
        try {
          this.textController.closeSelectionMenu();
        } catch (_err) {
          // Ignore when controller is detached.
        }
        return true;
      }
      return false;
    }
  };

  aboutToAppear(): void {
    try {
      recordStageHostContext(this.getUIContext());
    } catch (_err) {
      // Ignore if detached.
    }
    try {
      this.applyStyledString(false);
    } catch (_err) {
      this.lastAppliedSig = '';
    }
  }

  @Monitor(
    'rowKey',
    'contentKey',
    'blockVersion',
    'spans',
    'renderedPlainText',
    'headingLevel',
    'colorKind',
    'hostId',
    'cwd',
    'baseFilePath',
    'store.palette'
  )
  onRichTextInputsChanged(_mon: IMonitor): void {
    if (this.isTextAttached) {
      this.applyStyledString(false);
    }
  }

  aboutToRecycle(): void {
    this.isTextAttached = false;
    this.lastAppliedSig = '';
  }

  aboutToReuse(): void {
    try {
      recordStageHostContext(this.getUIContext());
    } catch (_err) {
      // Ignore if detached.
    }
    this.isTextAttached = true;
    this.applyStyledString(true);
  }

  private applyStyledString(force: boolean): void {
    const isDark = this.store.palette.isDark;
    const scopeHostId = this.hostId;
    const scopeCwd = this.cwd;
    const scopeBaseFilePath = this.baseFilePath;
    const sig = `${this.rowKey}|${this.contentKey}|v${this.blockVersion}|h${this.headingLevel}|${this.colorKind}|${isDark ? 1 : 0}|${this.spans.length}|${this.renderedPlainText.length}|${scopeHostId}|${scopeCwd}|${scopeBaseFilePath}`;
    if (!force && sig === this.lastAppliedSig) {
      return;
    }
    const interactiveScopeKey = `${scopeHostId}\u0000${scopeCwd}\u0000${scopeBaseFilePath}`;
    const styled = buildOrGetInlineStyledString(
      this.contentKey,
      this.spans,
      this.headingLevel,
      isDark,
      this.colorKind,
      (href: string): void => {
        dispatchCachedMarkdownLink(href, scopeHostId, scopeCwd, scopeBaseFilePath);
      },
      dispatchCachedMathLightbox,
      !this.isStreaming,
      interactiveScopeKey
    );
    try {
      this.textController.setStyledString(styled);
      this.lastAppliedSig = sig;
    } catch (_err) {
      // Clear sig so `Text.onAppear` reliably retries once controller attaches.
      this.lastAppliedSig = '';
    }
  }

  build() {
    Text(undefined, { controller: this.textController })
      .width('100%')
      .letterSpacing(this.headingLevel === 1 ? -0.2 : (this.headingLevel === 2 ? -0.15 : 0.15))
      .wordBreak(WordBreak.BREAK_WORD)
      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
      .copyOption(CopyOptions.LocalDevice)
      .editMenuOptions(this.quoteEditMenu)
      .onAppear(() => {
        try {
          recordStageHostContext(this.getUIContext());
        } catch (_err) {
          // Ignore if detached.
        }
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
  @Param baseFilePath: string = '';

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
        sp.inline_code ||
        isInlineMathDto(sp)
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
                    if (isInlineMathDto(sp)) {
                      if (sp.math_complex === true) {
                        Span(resolveInlineMathCapsulePiece())
                          .fontSize(OrbitTokens.FONT_META)
                          .fontWeight(FontWeight.Medium)
                          .fontColor(ORBIT_COLOR.fgPrimary)
                          .fontFamily(OrbitTokens.FAMILY_MONO)
                          .textBackgroundStyle({ color: ORBIT_COLOR.accentPrimarySoft, radius: 4 })
                          .onClick((): void => {
                            this.store.openMathLightbox(
                              sp.text,
                              sp.math_ml ?? '',
                              this.store.palette.isDark
                            );
                          })
                      } else if (sp.math_ml !== undefined && sp.math_ml !== null && sp.math_ml.length > 0) {
                        Span(resolveInlineMathDtoDisplayText(sp))
                          .fontSize(OrbitTokens.FONT_META)
                          .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Normal)
                          .fontStyle(FontStyle.Italic)
                          .fontColor(sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                          .fontFamily(OrbitTokens.FAMILY_MONO)
                          .decoration({
                            type: sp.strikethrough ? TextDecorationType.LineThrough : TextDecorationType.None,
                            color: sp.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                          })
                          .onClick((): void => {
                            this.store.openMathLightbox(
                              sp.text,
                              sp.math_ml ?? '',
                              this.store.palette.isDark
                            );
                          })
                      } else {
                        Span(resolveInlineMathDtoDisplayText(sp))
                          .fontSize(OrbitTokens.FONT_META)
                          .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Normal)
                          .fontStyle(FontStyle.Italic)
                          .fontColor(sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                          .fontFamily(OrbitTokens.FAMILY_MONO)
                          .decoration({
                            type: sp.strikethrough ? TextDecorationType.LineThrough : TextDecorationType.None,
                            color: sp.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                          })
                      }
                    } else if (sp.link_url !== null && sp.link_url.length > 0) {
                      Span(sp.inline_code ? `\u202F${sp.text}\u202F` : sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Medium)
                        .fontStyle(sp.italic ? FontStyle.Italic : FontStyle.Normal)
                        .fontColor(sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                        .fontFamily(sp.inline_code ? OrbitTokens.FAMILY_MONO : undefined)
                        .textBackgroundStyle({
                          color: sp.inline_code ? ORBIT_COLOR.subtleSurface : Color.Transparent,
                          radius: sp.inline_code ? 4 : 0
                        })
                        .decoration({
                          type: sp.strikethrough
                            ? TextDecorationType.LineThrough
                            : TextDecorationType.Underline,
                          color: sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary
                        })
                        .onClick((): void => {
                          if (sp.link_url !== null) {
                            openStageMarkdownLink(
                              this.store,
                              this.getUIContext().getHostContext(),
                              sp.link_url,
                              this.hostId,
                              this.cwd,
                              this.baseFilePath
                            );
                          }
                        })
                    } else {
                      Span(sp.inline_code ? `\u202F${sp.text}\u202F` : sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(
                          sp.bold
                            ? FontWeight.Bold
                            : (sp.inline_code ? FontWeight.Medium : FontWeight.Normal)
                        )
                        .fontStyle(sp.italic ? FontStyle.Italic : FontStyle.Normal)
                        .fontColor(sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                        .fontFamily(sp.inline_code ? OrbitTokens.FAMILY_MONO : undefined)
                        .textBackgroundStyle({
                          color: sp.inline_code ? ORBIT_COLOR.subtleSurface : Color.Transparent,
                          radius: sp.inline_code ? 4 : 0
                        })
                        .decoration({
                          type: sp.strikethrough ? TextDecorationType.LineThrough : TextDecorationType.None,
                          color: sp.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                        })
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
          .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 88)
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
      this.rowIndex % 2 === 1 ? $r('app.color.orbit_table_stripe') : ORBIT_COLOR.canvas
    )
    .border({
      width: { bottom: this.rowIndex < this.totalRows - 1 ? OrbitTokens.HAIRLINE : 0 },
      color: ORBIT_COLOR.hairline
    })
  }
}

@ReusableV2
@ComponentV2
export struct MarkdownTableBox {
  @Param blockId: string = '';
  @Param headers: string[] = [];
  @Param headerSpans: OrbitInlineSpanModel[][] = [];
  @Param rows: string[][] = [];
  @Param rowModels: OrbitTableRowModel[] = [];
  @Param contentVersion: number = 0;
  @Param alignments: string[] = [];
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param baseFilePath: string = '';
  @Param inSheet: boolean = false;

  @Local private viewportWidthVp: number = computeInitialTableViewportWidthVp(
    OrbitHarmonyStore.getInstance().windowWidthVp
  );
  @Local private fontScaleFactor: number = 1.0;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly tableHScroller: Scroller = new Scroller();

  private resetHorizontalScroll(): void {
    try {
      this.tableHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Ignore when scroller is detached during recycle.
    }
  }

  private refreshFontScale(): void {
    try {
      const next: number = resolveClampedTableFontScale(this.getUIContext());
      if (Math.abs(next - this.fontScaleFactor) >= 0.05) {
        this.fontScaleFactor = next;
      }
    } catch (_err) {
      // Ignore when detached.
    }
  }

  aboutToAppear(): void {
    if (this.viewportWidthVp <= 0) {
      this.viewportWidthVp = computeInitialTableViewportWidthVp(this.store.windowWidthVp);
    }
    this.refreshFontScale();
  }

  aboutToRecycle(): void {
    this.resetHorizontalScroll();
  }

  aboutToReuse(): void {
    this.resetHorizontalScroll();
    this.refreshFontScale();
  }

  @Monitor('blockId')
  onTableBlockIdChanged(_mon: IMonitor): void {
    this.resetHorizontalScroll();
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
  get hasHeaderRow(): boolean {
    return this.headers.length > 0 || this.headerSpans.length > 0;
  }

  @Computed
  get colCount(): number {
    let maxCols = Math.max(this.headers.length, this.headerSpans.length);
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

  private headerPlainTextAt(cIdx: number): string {
    if (cIdx < this.headers.length && this.headers[cIdx].length > 0) {
      return this.headers[cIdx];
    }
    if (cIdx < this.headerSpans.length) {
      return joinInlineSpanModelTexts(this.headerSpans[cIdx]);
    }
    return '';
  }

  private headerSpansAt(cIdx: number): OrbitInlineSpanModel[] {
    return cIdx < this.headerSpans.length ? this.headerSpans[cIdx] : [];
  }

  private isHeaderCellRich(cIdx: number): boolean {
    return cIdx < this.headerSpans.length && headerCellHasRichFormatting(this.headerSpans[cIdx]);
  }

  @Computed
  get colWidths(): number[] {
    const widths: number[] = [];
    const rows = this.effectiveRowModels;
    const headerLen: number = Math.max(this.headers.length, this.headerSpans.length);
    const effectiveScale: number = 1.0 + (this.fontScaleFactor - 1.0) * 0.65;
    const unitVp: number = 7.8 * effectiveScale;
    const maxColVp: number = Math.round(TABLE_MAX_COL_WIDTH_VP * effectiveScale);
    let totalNatural = 0;
    for (let c = 0; c < this.colCount; c++) {
      let maxUnits = c < headerLen ? estimateDisplayUnits(this.headerPlainTextAt(c)) : 4;
      for (let r = 0; r < rows.length; r++) {
        if (c < rows[r].cells.length) {
          const cellUnits = estimateDisplayUnits(rows[r].cells[c]);
          if (cellUnits > maxUnits) {
            maxUnits = cellUnits;
          }
        }
      }
      const rawVp = Math.ceil((maxUnits * unitVp + 28) / 4) * 4;
      const clamped = Math.min(maxColVp, Math.max(TABLE_MIN_COL_WIDTH_VP, rawVp));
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

  @Computed
  get markdownTableText(): string {
    return buildMarkdownTableCopyText(
      this.headers,
      this.headerSpans,
      this.effectiveRowModels,
      this.alignments,
      this.colCount
    );
  }

  private colAlignAt(cIdx: number): string {
    return cIdx < this.alignments.length ? this.alignments[cIdx] : 'left';
  }

  private resolveTableLightboxTitle(): string {
    const res = $r('app.string.stage_table_fullscreen');
    const resolved = this.store.resolveResourceText(res, '');
    if (resolved.length > 0) {
      return resolved;
    }
    try {
      const ctx = this.getUIContext().getHostContext();
      if (ctx !== undefined) {
        const text = ctx.resourceManager.getStringSync(res.id);
        if (typeof text === 'string' && text.trim().length > 0) {
          return text.trim();
        }
      }
    } catch (_err) {
      // Fall back cleanly when host context is unavailable.
    }
    return '';
  }

  private openTableLightbox(): void {
    const headerTexts: string[] = [];
    for (let c = 0; c < this.colCount; c++) {
      headerTexts.push(this.headerPlainTextAt(c));
    }
    const bodyRows: string[][] = [];
    const models = this.effectiveRowModels;
    for (let r = 0; r < models.length; r++) {
      bodyRows.push(models[r].cells);
    }
    const html: string = buildTableLightboxHtml(
      headerTexts,
      bodyRows,
      this.alignments,
      this.store.palette.isDark,
      this.store.safeBottomVp
    );
    const title: string = this.resolveTableLightboxTitle();
    this.store.shellStore.openModal({
      kind: 'diagram_viewer',
      title: title,
      diagramKind: '',
      diagramLanguage: 'markdown',
      diagramSource: this.markdownTableText,
      diagramSvg: '',
      lightboxContentKind: 'table',
      lightboxHtml: html
    });
    this.store.triggerHapticPreset('selection');
  }

  build() {
    Column() {
      if (this.colCount > 0) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.stage_table_dimensions', this.effectiveRowModels.length, this.colCount))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)

          Blank()

          OrbitCopyIconButton({
            content: this.markdownTableText,
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.CONTROL_PILL_MD,
            iconSize: 14,
            minHitSize: OrbitTokens.HIT_COMPACT
          })

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
              .fontSize(14)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.iconSecondary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .padding(0)
          .backgroundColor(Color.Transparent)
          .responseRegion({
            x: -4,
            y: -4,
            width: OrbitTokens.HIT_COMPACT,
            height: OrbitTokens.HIT_COMPACT
          })
          .accessibilityText($r('app.string.action_expand'))
          .onClick((): void => {
            this.openTableLightbox();
          })
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_XS,
          top: OrbitTokens.SPACE_MICRO,
          bottom: OrbitTokens.SPACE_MICRO
        })
        .backgroundColor(ORBIT_COLOR.code)
        .alignItems(VerticalAlign.Center)
        .border({
          width: { bottom: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })
      }

      // Place horizontal Scroll directly inside the bordered Column (never inside an auto-height
      // Stack alongside a `height('100%')` sibling, which expands the ListItem to viewport height
      // and leaves large vertical whitespace above & below the table). Use native `fadingEdge`
      // for wide-table horizontal scroll cues with zero extra layout nodes.
      Scroll(this.tableHScroller) {
        Column() {
          if (this.hasHeaderRow) {
            Row() {
              ForEach(
                this.colIndices,
                (cIdx: number) => {
                  Row() {
                    if (this.isHeaderCellRich(cIdx)) {
                      Text() {
                        ForEach(
                          this.headerSpansAt(cIdx),
                          (hSpan: OrbitInlineSpanModel) => {
                            if (isInlineMathModel(hSpan)) {
                              if (hSpan.mathComplex) {
                                Span(resolveInlineMathModelCapsuleText(hSpan))
                                  .fontSize(OrbitTokens.FONT_META)
                                  .fontWeight(FontWeight.Bold)
                                  .fontColor(ORBIT_COLOR.fgPrimary)
                                  .fontFamily(OrbitTokens.FAMILY_MONO)
                                  .textBackgroundStyle({ color: ORBIT_COLOR.accentPrimarySoft, radius: 4 })
                                  .onClick((): void => {
                                    this.store.openMathLightbox(
                                      hSpan.text,
                                      hSpan.mathMl,
                                      this.store.palette.isDark
                                    );
                                  })
                              } else if (hSpan.mathMl.length > 0) {
                                Span(resolveInlineMathModelDisplayText(hSpan))
                                  .fontSize(OrbitTokens.FONT_META)
                                  .fontWeight(FontWeight.Bold)
                                  .fontStyle(FontStyle.Italic)
                                  .fontColor(hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                                  .fontFamily(OrbitTokens.FAMILY_MONO)
                                  .decoration({
                                    type: hSpan.strikethrough
                                      ? TextDecorationType.LineThrough
                                      : TextDecorationType.None,
                                    color: hSpan.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                                  })
                                  .onClick((): void => {
                                    this.store.openMathLightbox(
                                      hSpan.text,
                                      hSpan.mathMl,
                                      this.store.palette.isDark
                                    );
                                  })
                              } else {
                                Span(resolveInlineMathModelDisplayText(hSpan))
                                  .fontSize(OrbitTokens.FONT_META)
                                  .fontWeight(FontWeight.Bold)
                                  .fontStyle(FontStyle.Italic)
                                  .fontColor(hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                                  .fontFamily(OrbitTokens.FAMILY_MONO)
                                  .decoration({
                                    type: hSpan.strikethrough
                                      ? TextDecorationType.LineThrough
                                      : TextDecorationType.None,
                                    color: hSpan.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                                  })
                              }
                            } else if (hSpan.href.length > 0) {
                              Span(hSpan.inlineCode ? `\u202F${hSpan.text}\u202F` : hSpan.text)
                                .fontSize(OrbitTokens.FONT_META)
                                .fontWeight(FontWeight.Bold)
                                .fontStyle(hSpan.italic ? FontStyle.Italic : FontStyle.Normal)
                                .fontColor(hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                                .fontFamily(hSpan.inlineCode ? OrbitTokens.FAMILY_MONO : undefined)
                                .textBackgroundStyle({
                                  color: hSpan.inlineCode ? ORBIT_COLOR.canvas : Color.Transparent,
                                  radius: hSpan.inlineCode ? 4 : 0
                                })
                                .decoration({
                                  type: hSpan.strikethrough
                                    ? TextDecorationType.LineThrough
                                    : TextDecorationType.Underline,
                                  color: hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary
                                })
                                .onClick((): void => {
                                  openStageMarkdownLink(
                                    this.store,
                                    this.getUIContext().getHostContext(),
                                    hSpan.href,
                                    this.hostId,
                                    this.cwd,
                                    this.baseFilePath
                                  );
                                })
                            } else {
                              Span(hSpan.inlineCode ? `\u202F${hSpan.text}\u202F` : hSpan.text)
                                .fontSize(OrbitTokens.FONT_META)
                                .fontWeight(FontWeight.Bold)
                                .fontStyle(hSpan.italic ? FontStyle.Italic : FontStyle.Normal)
                                .fontColor(hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                                .fontFamily(hSpan.inlineCode ? OrbitTokens.FAMILY_MONO : undefined)
                                .textBackgroundStyle({
                                  color: hSpan.inlineCode ? ORBIT_COLOR.canvas : Color.Transparent,
                                  radius: hSpan.inlineCode ? 4 : 0
                                })
                                .decoration({
                                  type: hSpan.strikethrough
                                    ? TextDecorationType.LineThrough
                                    : TextDecorationType.None,
                                  color: hSpan.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                                })
                            }
                          },
                          (hSpan: OrbitInlineSpanModel, hsIdx: number): string =>
                            hashTableHeaderSpanKey(cIdx, hsIdx, hSpan)
                        )
                      }
                      .width('100%')
                      .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                      .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
                      .wordBreak(WordBreak.BREAK_WORD)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                      .copyOption(CopyOptions.LocalDevice)
                    } else {
                      Text(this.headerPlainTextAt(cIdx))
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
                  }
                  .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 88)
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
                  cwd: this.cwd,
                  baseFilePath: this.baseFilePath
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
        if (!this.inSheet) {
          handleOrbitHorizontalScrollTouch(event, this.tableHScroller);
        }
      })
      .onWillScroll(
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
          if (!this.inSheet) {
            return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.tableHScroller);
          }
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        if (!this.inSheet) {
          handleOrbitHorizontalDidScroll(xOffset, scrollState);
        }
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
  @Param isStreaming: boolean = false;
  @Param inSheet: boolean = false;

  @Local showLineNumbers: boolean = true;
  @Local private codeExpanded: boolean = false;
  @Local private hasTruncatedCodeLine: boolean = false;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly textController: TextController = new TextController();
  private readonly codeHScroller: Scroller = new Scroller();
  private lastAppliedSig: string = '';
  private lastAppliedRawCode: string = '';
  private lastAppliedLines: HighlightedLineDto[] | null = null;
  private lastAppliedRawCodeLines: string[] | null = null;
  private isTextAttached: boolean = false;

  private clearAppliedCache(): void {
    this.lastAppliedSig = '';
    this.lastAppliedRawCode = '';
    this.lastAppliedLines = null;
    this.lastAppliedRawCodeLines = null;
  }

  aboutToAppear(): void {
    try {
      this.applyCodeStyledString(false);
    } catch (_err) {
      this.clearAppliedCache();
    }
  }

  aboutToRecycle(): void {
    this.isTextAttached = false;
    this.codeExpanded = false;
    this.hasTruncatedCodeLine = false;
    this.clearAppliedCache();
  }

  aboutToReuse(): void {
    if (!this.showLineNumbers) {
      this.showLineNumbers = true;
    }
    if (this.codeExpanded) {
      this.codeExpanded = false;
    }
    if (this.hasTruncatedCodeLine) {
      this.hasTruncatedCodeLine = false;
    }
    try {
      this.codeHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Ignore when scroller is detached during recycle.
    }
    this.isTextAttached = true;
    this.applyCodeStyledString(true);
  }

  @Monitor('blockId')
  onBlockIdChanged(_mon: IMonitor): void {
    if (!this.showLineNumbers) {
      this.showLineNumbers = true;
    }
    if (this.codeExpanded) {
      this.codeExpanded = false;
    }
    if (this.hasTruncatedCodeLine) {
      this.hasTruncatedCodeLine = false;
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
    'codeExpanded',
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

  @Computed
  get isCollapsibleCode(): boolean {
    return this.displayedLineCount > CODE_COLLAPSE_THRESHOLD_LINES;
  }

  @Computed
  get isCodeCollapsed(): boolean {
    return this.isCollapsibleCode && !this.codeExpanded;
  }

  @Computed
  get visibleLineCount(): number {
    if (this.isCodeCollapsed) {
      return Math.min(CODE_COLLAPSED_VISIBLE_LINES, this.displayedLineCount);
    }
    return this.displayedLineCount;
  }

  @Computed
  get gutterLineNumbersText(): string {
    if (!this.effectiveShowLineNumbers || this.visibleLineCount <= 0) {
      return '';
    }
    return buildCodeGutterText(this.lines, this.visibleLineCount);
  }

  @Computed
  get totalRawCharCount(): number {
    return computeTotalCodeChars(this.rawCode, this.rawCodeLines, this.lines);
  }

  private applyCodeStyledString(force: boolean): void {
    const isDark = this.store.palette.isDark;
    const isCollapsed = this.isCodeCollapsed;
    const lineLimit: number = isCollapsed ? CODE_COLLAPSED_VISIBLE_LINES : Number.MAX_SAFE_INTEGER;
    const collapseTag: string = isCollapsed ? `c${CODE_COLLAPSED_VISIBLE_LINES}` : 'f';
    const modeSuffix = `${isDark ? 1 : 0}|${collapseTag}`;
    let effectiveKey = '';
    let nextSig = '';
    let canCache: boolean = !this.isStreaming;
    if (this.contentKey.length > 0) {
      nextSig = `k:${this.contentKey}|${modeSuffix}`;
      if (!force && nextSig === this.lastAppliedSig) {
        return;
      }
      effectiveKey = isCollapsed ? `${this.contentKey}|${collapseTag}` : this.contentKey;
    } else {
      const sameRefs =
        this.rawCode === this.lastAppliedRawCode &&
        this.lines === this.lastAppliedLines &&
        this.rawCodeLines === this.lastAppliedRawCodeLines;
      nextSig = `u:${this.language}|${this.blockVersion}|${modeSuffix}`;
      if (!force && sameRefs && nextSig === this.lastAppliedSig) {
        return;
      }
      if (canCache && this.rawCode.length <= UNKEYED_CODE_CACHE_MAX_CHARS) {
        const baseFp = computeCodeContentFingerprint(
          this.language,
          this.rawCode,
          this.rawCodeLines,
          this.lines
        );
        effectiveKey = isCollapsed ? `${baseFp}|${collapseTag}` : baseFp;
      } else {
        canCache = false;
      }
    }

    let displayLines: HighlightedLineDto[] = [];
    let displayRawLines: string[] = [];
    let displayRawCode: string = '';
    let truncatedLine: boolean = false;
    if (this.lines.length > 0) {
      const prepared = prepareHighlightedLinesForDisplay(
        this.lines,
        lineLimit,
        MAX_DISPLAY_CODE_LINE_CHARS
      );
      displayLines = prepared.lines;
      truncatedLine = prepared.truncatedLine;
    } else if (this.rawCodeLines.length > 0) {
      const prepared = prepareRawLinesForDisplay(
        this.rawCodeLines,
        lineLimit,
        MAX_DISPLAY_CODE_LINE_CHARS
      );
      displayRawLines = prepared.lines;
      truncatedLine = prepared.truncatedLine;
    } else {
      const prepared = prepareRawCodeForDisplay(
        this.rawCode,
        lineLimit,
        MAX_DISPLAY_CODE_LINE_CHARS
      );
      displayRawCode = prepared.text;
      truncatedLine = prepared.truncatedLine;
    }

    if (this.hasTruncatedCodeLine !== truncatedLine) {
      this.hasTruncatedCodeLine = truncatedLine;
    }

    const styled = buildOrGetCodeStyledString(
      effectiveKey,
      displayLines,
      displayRawLines,
      isDark,
      false,
      displayRawCode,
      canCache
    );
    try {
      this.textController.setStyledString(styled);
      this.lastAppliedSig = nextSig;
      if (this.contentKey.length === 0) {
        this.lastAppliedRawCode = this.rawCode;
        this.lastAppliedLines = this.lines;
        this.lastAppliedRawCodeLines = this.rawCodeLines;
      }
    } catch (_err) {
      // Clear cached signature so `Text.onAppear` reliably retries once attached.
      this.clearAppliedCache();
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

      Row() {
        if (this.effectiveShowLineNumbers && this.visibleLineCount > 0) {
          Text(this.gutterLineNumbersText)
            .fontSize(OrbitTokens.FONT_META)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontColor(ORBIT_COLOR.fgMuted)
            .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
            .fontFeature('"tnum" 1')
            .textAlign(TextAlign.End)
            .copyOption(CopyOptions.None)
            .accessibilityLevel('no')
            .constraintSize({ minWidth: 34 })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_MD,
              bottom: OrbitTokens.SPACE_MD
            })
            .border({
              width: { right: OrbitTokens.HAIRLINE },
              color: ORBIT_COLOR.hairline
            })
            .flexShrink(0)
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
                this.clearAppliedCache();
              })
          }
          .alignItems(HorizontalAlign.Start)
          .padding({
            left: (this.effectiveShowLineNumbers && this.visibleLineCount > 0)
              ? OrbitTokens.SPACE_SM
              : OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_MD,
            bottom: OrbitTokens.SPACE_MD
          })
        }
        .align(Alignment.TopStart)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
        .onTouch((event: TouchEvent): void => {
          if (!this.inSheet) {
            handleOrbitHorizontalScrollTouch(event, this.codeHScroller);
          }
        })
        .onWillScroll(
          (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
            if (!this.inSheet) {
              return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.codeHScroller);
            }
          }
        )
        .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
          if (!this.inSheet) {
            handleOrbitHorizontalDidScroll(xOffset, scrollState);
          }
        })
        .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      if (this.hasTruncatedCodeLine) {
        Text($r('app.string.stage_output_truncated_hint', this.totalRawCharCount))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .fontFeature('"tnum" 1')
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: this.isCollapsibleCode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM
          })
          .border({
            width: { top: OrbitTokens.HAIRLINE },
            color: ORBIT_COLOR.hairline
          })
      }

      if (this.isCollapsibleCode) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            SymbolGlyph(
              this.codeExpanded
                ? $r('sys.symbol.chevron_up')
                : $r('sys.symbol.chevron_down')
            )
              .fontSize(12)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.fgSecondary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)

            Text(
              this.codeExpanded
                ? $r('app.string.stage_code_collapse')
                : $r('app.string.git_show_all_lines', this.displayedLineCount)
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .backgroundColor(Color.Transparent)
        .border({
          width: { top: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })
        .onClick((): void => {
          this.codeExpanded = !this.codeExpanded;
          this.store.triggerHapticPreset('selection');
        })
      }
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
  @Param inSheet: boolean = false;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly mathHScroller: Scroller = new Scroller();
  private lastBlockKey: string = '';

  @Computed
  get rawLatexSource(): string {
    return this.block.mathTex.length > 0 ? this.block.mathTex : this.block.plainText;
  }

  private openFormulaLightbox(): void {
    this.store.openMathLightbox(
      this.rawLatexSource,
      this.block.mathMl,
      this.store.palette.isDark
    );
  }

  aboutToAppear(): void {
    this.lastBlockKey = this.block.blockKey;
  }

  aboutToReuse(): void {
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
          if (this.rawLatexSource.length > 0) {
            OrbitCopyIconButton({
              content: this.rawLatexSource,
              accessibilityLabel: $r('app.string.action_copy'),
              buttonSize: OrbitTokens.HIT_COMPACT
            })
          }
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 4 }) {
              Text($r('app.string.action_expand'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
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
            this.openFormulaLightbox();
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
          if (!this.inSheet) {
            handleOrbitHorizontalScrollTouch(event, this.mathHScroller);
          }
        })
        .onWillScroll(
          (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
            if (!this.inSheet) {
              return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.mathHScroller);
            }
          }
        )
        .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
          if (!this.inSheet) {
            handleOrbitHorizontalDidScroll(xOffset, scrollState);
          }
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
      Row({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Text($r('app.string.math_block_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Bold))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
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
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .alignItems(VerticalAlign.Center)
        .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
        .onClick((): void => {
          this.openFormulaLightbox();
        })

        if (this.rawLatexSource.length > 0) {
          OrbitCopyIconButton({
            content: this.rawLatexSource,
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.accentPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
        .onClick((): void => {
          this.openFormulaLightbox();
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .alignItems(VerticalAlign.Center)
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
  @Param turnIndex: number = -1;
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param baseFilePath: string = '';
  @Param isStreaming: boolean = false;
  @Param inSheet: boolean = false;

  @Local private convertedDtoBlocks: OrbitRichBlockModel[] = [];

  aboutToAppear(): void {
    this.rebuildDtoBlocksIfNeeded();
  }

  aboutToReuse(): void {
    this.rebuildDtoBlocksIfNeeded();
  }

  @Monitor('blocks', 'modelBlocks')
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
        cwd: this.cwd,
        baseFilePath: this.baseFilePath,
        isStreaming: this.isStreaming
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
                  Stack({ alignContent: Alignment.Center }) {
                    // Zero-width prose-line spacer keeps the checkbox vertically centered against
                    // the first line of text at every font scale (1.0x–2.0x) without fixed top-margin drift.
                    Text(' ') // i18n-ignore
                      .fontSize(OrbitTokens.FONT_BODY)
                      .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                      .width(0)
                      .accessibilityLevel('no')

                    SymbolGlyph(
                      blk.checked === true
                        ? $r('sys.symbol.checkmark_square_fill')
                        : $r('sys.symbol.square')
                    )
                      .fontSize(16)
                      .minFontScale(1)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .fontColor([
                        blk.checked === true
                          ? ORBIT_COLOR.statusDirect
                          : ORBIT_COLOR.fgMuted
                      ])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .accessibilityLevel('no')
                  }
                  .flexShrink(0)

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
                    .constraintSize({ minWidth: 24 })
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
                    .constraintSize({ minWidth: 12 })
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
                color: $r('app.color.orbit_blockquote_bar')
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
                  diagramBlockId: blk.blockKey,
                  isStreaming: this.isStreaming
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
                  blockVersion: blk.blockVersion,
                  isStreaming: this.isStreaming,
                  inSheet: this.inSheet
                })
                  .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
              }
            } else if (blk.kind === 'table') {
              MarkdownTableBox({
                blockId: blk.blockKey,
                headers: blk.tableHeaderTexts,
                headerSpans: extractRichHeaderSpans(blk.tableHeaderSpans),
                rows: blk.tableRowTexts,
                rowModels: blk.tableRowModels,
                contentVersion: blk.tableContentVersion,
                alignments: blk.tableAlignments,
                hostId: this.hostId,
                cwd: this.cwd,
                baseFilePath: this.baseFilePath,
                inSheet: this.inSheet
              })
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'math_block') {
              OrbitMathBlockCard({ block: blk, inSheet: this.inSheet })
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
