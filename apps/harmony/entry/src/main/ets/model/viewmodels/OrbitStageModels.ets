import {
  DiffFileDto,
  GuardianAssessmentDto,
  HighlightedLineDto,
  InlineSpanDto,
  PermissionCheckpointRefDto,
  PromptBadgeDto,
  QuestionItemDto,
  RichBlockDto,
  StageTurnDto,
  TableCellDto,
  TableRowDto,
  TimelineItemDto,
  ToolCallDetailDto,
  ToolStepDescriptorDto,
  TurnCompactionItemDto,
  TurnFileDiffSummaryDto,
  TurnFoldHintDto,
  TurnLiveSegmentDto,
  WorkSummaryClauseDto
} from '../OrbitTypes';

function fnv1aUpdate(hash: number, str: string): number {
  let h = hash >>> 0;
  for (let i = 0; i < str.length; i++) {
    h ^= str.charCodeAt(i);
    h = Math.imul(h, 16777619) >>> 0;
  }
  return h;
}

function fnv1aSep(hash: number): number {
  let h = (hash ^ 0x1f) >>> 0;
  h = Math.imul(h, 16777619) >>> 0;
  return h;
}

function resolveSpanKind(dto: InlineSpanDto): string {
  if (dto.math_ml !== undefined && dto.math_ml !== null && dto.math_ml.length > 0) {
    return 'math';
  }
  if (dto.link_url !== null && dto.link_url.length > 0) {
    return 'link';
  }
  if (dto.inline_code) {
    return 'code';
  }
  if (dto.bold) {
    return 'strong';
  }
  if (dto.italic) {
    return 'em';
  }
  if (dto.strikethrough) {
    return 'strikethrough';
  }
  return 'text';
}

function normalizeTableHeaders(rawHeaders: (string | TableCellDto)[] | undefined): TableCellDto[] {
  if (rawHeaders === undefined || rawHeaders.length === 0) {
    return [];
  }
  const out: TableCellDto[] = [];
  for (let i = 0; i < rawHeaders.length; i++) {
    const h = rawHeaders[i];
    if (typeof h === 'string') {
      out.push({
        spans: [{
          text: h,
          bold: false,
          italic: false,
          strikethrough: false,
          inline_code: false,
          link_url: null
        }]
      });
    } else {
      out.push(h);
    }
  }
  return out;
}

function normalizeTableRows(rawRows: (string[] | TableRowDto)[] | undefined): TableRowDto[] {
  if (rawRows === undefined || rawRows.length === 0) {
    return [];
  }
  const out: TableRowDto[] = [];
  for (let i = 0; i < rawRows.length; i++) {
    const r = rawRows[i];
    if (Array.isArray(r)) {
      const cells: TableCellDto[] = [];
      for (let c = 0; c < r.length; c++) {
        cells.push({
          spans: [{
            text: r[c],
            bold: false,
            italic: false,
            strikethrough: false,
            inline_code: false,
            link_url: null
          }]
        });
      }
      out.push({ cells: cells });
    } else {
      out.push(r);
    }
  }
  return out;
}

function hashInlineSpanDto(hash: number, sp: InlineSpanDto): number {
  let h = fnv1aSep(hash);
  h = fnv1aUpdate(h, sp.text);
  h = fnv1aUpdate(
    h,
    `${sp.bold ? 1 : 0}${sp.italic ? 1 : 0}${sp.strikethrough ? 1 : 0}${sp.inline_code ? 1 : 0}${sp.math_complex === true ? 1 : 0}${sp.link_url ?? ''}${sp.math_unicode ?? ''}${sp.math_ml ?? ''}`
  );
  return h;
}

function inlineSpanDtoEqual(a: InlineSpanDto, b: InlineSpanDto): boolean {
  return (
    a.text === b.text &&
    (a.link_url ?? '') === (b.link_url ?? '') &&
    a.inline_code === b.inline_code &&
    a.bold === b.bold &&
    a.italic === b.italic &&
    a.strikethrough === b.strikethrough &&
    (a.math_ml ?? '') === (b.math_ml ?? '') &&
    (a.math_unicode ?? '') === (b.math_unicode ?? '') &&
    (a.math_complex === true) === (b.math_complex === true)
  );
}

function tableCellSpanListsEqual(a: InlineSpanDto[][], b: InlineSpanDto[][]): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    const ca = a[i];
    const cb = b[i];
    if (ca.length !== cb.length) {
      return false;
    }
    for (let j = 0; j < ca.length; j++) {
      if (!inlineSpanDtoEqual(ca[j], cb[j])) {
        return false;
      }
    }
  }
  return true;
}

function formatInlineCodeQuoteSource(code: string): string {
  if (code.indexOf('`') < 0) {
    return `\`${code}\``;
  }
  let maxRun = 1;
  let cur = 0;
  for (let i = 0; i < code.length; i++) {
    if (code.charCodeAt(i) === 96) {
      cur += 1;
      if (cur > maxRun) {
        maxRun = cur;
      }
    } else {
      cur = 0;
    }
  }
  const fence = '`'.repeat(maxRun + 1);
  const pad = code.startsWith('`') || code.endsWith('`') ? ' ' : '';
  return `${fence}${pad}${code}${pad}${fence}`;
}

/**
 * Deterministic content signature computed strictly inside `patchFromDto` (never in `build()`).
 */
export function computeRichBlockContentSig(dto: RichBlockDto): string {
  if (dto.content_hash !== undefined && dto.content_hash.length > 0) {
    return `${dto.kind}:${dto.content_hash}`;
  }
  if (dto.kind === 'horizontal_rule') {
    return 'horizontal_rule';
  }
  let h = 2166136261 >>> 0;
  h = fnv1aUpdate(h, dto.kind);
  h = fnv1aSep(h);
  h = fnv1aUpdate(h, `${dto.level ?? 0}`);
  h = fnv1aSep(h);
  if (dto.language !== undefined) {
    h = fnv1aUpdate(h, dto.language);
  }
  h = fnv1aSep(h);
  if (dto.raw_code !== undefined) {
    h = fnv1aUpdate(h, dto.raw_code);
  }
  h = fnv1aSep(h);
  if (dto.diagram_kind !== undefined && dto.diagram_kind !== null) {
    h = fnv1aUpdate(h, dto.diagram_kind);
  }
  h = fnv1aSep(h);
  if (dto.tex !== undefined) {
    h = fnv1aUpdate(h, dto.tex);
  }
  if (dto.unicode_fallback !== undefined && dto.unicode_fallback !== null) {
    h = fnv1aUpdate(h, dto.unicode_fallback);
  }
  if (dto.url !== undefined) {
    h = fnv1aSep(h);
    h = fnv1aUpdate(h, dto.url);
  }
  if (dto.alt !== undefined) {
    h = fnv1aSep(h);
    h = fnv1aUpdate(h, dto.alt);
  }
  if (dto.media_kind !== undefined) {
    h = fnv1aSep(h);
    h = fnv1aUpdate(h, dto.media_kind);
  }
  h = fnv1aSep(h);
  h = fnv1aUpdate(h, `${dto.ordered === true ? 1 : 0}:${dto.index ?? 0}:${dto.checked === true ? 1 : (dto.checked === false ? 0 : -1)}:${dto.depth ?? 0}`);
  h = fnv1aSep(h);
  const spans = dto.spans ?? [];
  h = fnv1aUpdate(h, `s${spans.length}`);
  for (let i = 0; i < spans.length; i++) {
    h = hashInlineSpanDto(h, spans[i]);
  }
  const lines = dto.lines ?? [];
  if (lines.length > 0) {
    h = fnv1aSep(h);
    h = fnv1aUpdate(h, `l${lines.length}`);
    for (let i = 0; i < lines.length; i++) {
      const ln = lines[i];
      h = fnv1aUpdate(h, `${ln.line_number}:${ln.tokens.length}`);
      for (let t = 0; t < ln.tokens.length; t++) {
        h = fnv1aUpdate(h, ln.tokens[t].text);
      }
    }
  }
  const alignments = dto.alignments ?? [];
  if (alignments.length > 0) {
    h = fnv1aSep(h);
    h = fnv1aUpdate(h, `a${alignments.length}`);
    for (let i = 0; i < alignments.length; i++) {
      h = fnv1aSep(h);
      h = fnv1aUpdate(h, alignments[i]);
    }
  }
  const headers = dto.headers ?? [];
  if (headers.length > 0) {
    h = fnv1aSep(h);
    h = fnv1aUpdate(h, `h${headers.length}`);
    for (let i = 0; i < headers.length; i++) {
      h = fnv1aSep(h);
      const hd = headers[i];
      if (typeof hd === 'string') {
        h = fnv1aUpdate(h, hd);
      } else {
        for (let j = 0; j < hd.spans.length; j++) {
          h = hashInlineSpanDto(h, hd.spans[j]);
        }
      }
    }
  }
  const rows = dto.rows ?? [];
  if (rows.length > 0) {
    h = fnv1aSep(h);
    h = fnv1aUpdate(h, `r${rows.length}`);
    for (let i = 0; i < rows.length; i++) {
      h = fnv1aSep(h);
      const row = rows[i];
      if (Array.isArray(row)) {
        h = fnv1aUpdate(h, `c${row.length}`);
        for (let c = 0; c < row.length; c++) {
          h = fnv1aSep(h);
          h = fnv1aUpdate(h, row[c]);
        }
      } else {
        h = fnv1aUpdate(h, `c${row.cells.length}`);
        for (let c = 0; c < row.cells.length; c++) {
          h = fnv1aSep(h);
          const cellSpans = row.cells[c].spans;
          for (let j = 0; j < cellSpans.length; j++) {
            h = hashInlineSpanDto(h, cellSpans[j]);
          }
        }
      }
    }
  }
  return `${dto.kind}:${h.toString(16)}`;
}

export function deriveTimelineItemKey(dto: TimelineItemDto): string {
  if (dto.item_id !== undefined && dto.item_id.length > 0) {
    return `${dto.item_type}:${dto.item_id}`;
  }
  if (dto.call_id !== undefined && dto.call_id.length > 0) {
    return `${dto.item_type}:${dto.call_id}`;
  }
  if (dto.message_id !== undefined && dto.message_id.length > 0) {
    return `${dto.item_type}:${dto.message_id}`;
  }
  if (dto.request_id !== undefined && dto.request_id.length > 0) {
    return `${dto.item_type}:${dto.request_id}`;
  }
  return `${dto.item_type}:${dto.seq}`;
}

export function deriveRichBlockKey(dto: RichBlockDto, index: number): string {
  return `${dto.kind}#${index}`;
}

/**
 * Plain lightweight inline-span value object (zero `@ObservedV2` Proxy overhead).
 * Consumed strictly inside `buildOrGetInlineStyledString(...)`, which is invalidated by
 * parent `OrbitRichBlockModel.blockVersion` and `contentSig`.
 */
export class OrbitInlineSpanModel {
  readonly spanKey: string;
  kind: string = '';
  text: string = '';
  href: string = '';
  mathMl: string = '';
  mathUnicode: string = '';
  mathComplex: boolean = false;
  mathCapsulePiece: string = '';
  bold: boolean = false;
  italic: boolean = false;
  strikethrough: boolean = false;
  inlineCode: boolean = false;

  constructor(spanKey: string, dto?: InlineSpanDto, mathCapsulePiece: string = '') {
    this.spanKey = spanKey;
    if (dto !== undefined) {
      this.patchFromDto(dto, mathCapsulePiece);
    }
  }

  public patchFromDto(dto: InlineSpanDto, mathCapsulePiece: string = ''): void {
    const nextKind = resolveSpanKind(dto);
    if (this.kind !== nextKind) {
      this.kind = nextKind;
    }
    if (this.text !== dto.text) {
      this.text = dto.text;
    }
    const nextHref = dto.link_url ?? '';
    if (this.href !== nextHref) {
      this.href = nextHref;
    }
    const nextMathMl = dto.math_ml ?? '';
    if (this.mathMl !== nextMathMl) {
      this.mathMl = nextMathMl;
    }
    const nextMathUni = dto.math_unicode ?? '';
    if (this.mathUnicode !== nextMathUni) {
      this.mathUnicode = nextMathUni;
    }
    const nextMathComplex = dto.math_complex === true;
    if (this.mathComplex !== nextMathComplex) {
      this.mathComplex = nextMathComplex;
    }
    const nextCapsule = nextMathComplex
      ? (mathCapsulePiece.length > 0 ? mathCapsulePiece : resolveInlineMathCapsulePiece())
      : '';
    if (this.mathCapsulePiece !== nextCapsule) {
      this.mathCapsulePiece = nextCapsule;
    }
    if (this.bold !== dto.bold) {
      this.bold = dto.bold;
    }
    if (this.italic !== dto.italic) {
      this.italic = dto.italic;
    }
    if (this.strikethrough !== dto.strikethrough) {
      this.strikethrough = dto.strikethrough;
    }
    if (this.inlineCode !== dto.inline_code) {
      this.inlineCode = dto.inline_code;
    }
  }
}

function spansToPlainText(spans: InlineSpanDto[] | undefined): string {
  if (spans === undefined || spans.length === 0) {
    return '';
  }
  let out = '';
  for (let i = 0; i < spans.length; i++) {
    out += spans[i].text;
  }
  return out;
}

function tableHeadersToStrings(cells: TableCellDto[]): string[] {
  const out: string[] = [];
  for (let i = 0; i < cells.length; i++) {
    out.push(spansToPlainText(cells[i].spans));
  }
  return out;
}

function tableRowsToStrings(rows: TableRowDto[]): string[][] {
  const out: string[][] = [];
  for (let r = 0; r < rows.length; r++) {
    const rowCells: string[] = [];
    const cells = rows[r].cells;
    for (let c = 0; c < cells.length; c++) {
      rowCells.push(spansToPlainText(cells[c].spans));
    }
    out.push(rowCells);
  }
  return out;
}

export interface RenderedQuoteRangeMapping {
  displayStart: number;
  displayEnd: number;
  sourceText: string;
}

interface RenderedPlainTextResult {
  text: string;
  mappings: RenderedQuoteRangeMapping[];
}

const EMPTY_QUOTE_MAPPINGS: RenderedQuoteRangeMapping[] = [];
const EMPTY_INLINE_SPAN_MODELS: OrbitInlineSpanModel[] = [];
const EMPTY_STRINGS: string[] = [];
const EMPTY_STRING_ROWS: string[][] = [];
const EMPTY_HIGHLIGHTED_LINES: HighlightedLineDto[] = [];
const EMPTY_TABLE_ROW_MODELS: OrbitTableRowModel[] = [];
const EMPTY_HEADER_SPANS: InlineSpanDto[][] = [];
const EMPTY_TIMELINE_ITEMS: OrbitTimelineItemModel[] = [];
const ARRAY_PUSH_CHUNK_SIZE: number = 1024;

function pushAllChunked<T>(target: T[], items: T[]): void {
  const count = items.length;
  if (count === 0) {
    return;
  }
  if (count === 1) {
    target.push(items[0]);
    return;
  }
  if (count <= ARRAY_PUSH_CHUNK_SIZE) {
    target.push(...items);
    return;
  }
  for (let offset = 0; offset < count; offset += ARRAY_PUSH_CHUNK_SIZE) {
    const end = Math.min(offset + ARRAY_PUSH_CHUNK_SIZE, count);
    const chunk: T[] = items.slice(offset, end);
    target.push(...chunk);
  }
}

let stageResourceResolver: ((res: Resource) => string) | null = null;
let cachedMathCapsulePiece: string | null = null;
let nextTurnPatchToken: number = 1;

export function setStageResourceResolver(resolver: ((res: Resource) => string) | null): void {
  stageResourceResolver = resolver;
  cachedMathCapsulePiece = null;
}

export function invalidateStageResourceCache(): void {
  cachedMathCapsulePiece = null;
}

export function resolveInlineMathCapsulePiece(): string {
  if (cachedMathCapsulePiece !== null) {
    return cachedMathCapsulePiece;
  }
  const res = $r('app.string.math_block_label');
  if (stageResourceResolver !== null) {
    const resolved = stageResourceResolver(res).trim();
    if (resolved.length > 0) {
      cachedMathCapsulePiece = `\u202F${resolved}\u202F`;
      return cachedMathCapsulePiece;
    }
  }
  return '\u202FFormula\u202F'; // i18n-ignore
}

function quoteMappingsEqual(
  a: RenderedQuoteRangeMapping[],
  b: RenderedQuoteRangeMapping[]
): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (
      a[i].displayStart !== b[i].displayStart ||
      a[i].displayEnd !== b[i].displayEnd ||
      a[i].sourceText !== b[i].sourceText
    ) {
      return false;
    }
  }
  return true;
}

function buildRenderedPlainTextWithMappings(
  dto: RichBlockDto,
  mathCapsulePiece: string
): RenderedPlainTextResult {
  const spans = dto.spans ?? [];
  if (spans.length === 0) {
    return {
      text: dto.raw_code ?? dto.tex ?? '',
      mappings: EMPTY_QUOTE_MAPPINGS
    };
  }
  let mappings: RenderedQuoteRangeMapping[] | null = null;
  let out = '';
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    const hasMathMl = sp.math_ml !== undefined && sp.math_ml !== null && sp.math_ml.length > 0;
    const hasMathUni =
      sp.math_unicode !== undefined && sp.math_unicode !== null && sp.math_unicode.length > 0;
    const isMath = hasMathMl || hasMathUni || sp.math_complex === true;
    if (isMath) {
      if (sp.math_complex === true) {
        const displayStart = out.length;
        const placeholder =
          mathCapsulePiece.length > 0 ? mathCapsulePiece : resolveInlineMathCapsulePiece();
        out += placeholder;
        const trimmedTex = sp.text.trim();
        const sourceText = trimmedTex.startsWith('$') && trimmedTex.endsWith('$')
          ? trimmedTex
          : (trimmedTex.length > 0 ? `$${trimmedTex}$` : '');
        if (sourceText.length > 0) {
          if (mappings === null) {
            mappings = [];
          }
          mappings.push({
            displayStart: displayStart,
            displayEnd: out.length,
            sourceText: sourceText
          });
        }
      } else {
        out += hasMathUni ? (sp.math_unicode as string) : sp.text;
      }
    } else if (sp.inline_code) {
      const displayStart = out.length;
      // Preserve exact 1:1 UTF-16 offset alignment with `OrbitStyledTextCache` (`\u202F${text}\u202F`, len + 2)
      // while mapping selections back to clean Markdown `` `code` `` without doubled padding spaces.
      out += ` ${sp.text} `;
      if (sp.text.length > 0) {
        if (mappings === null) {
          mappings = [];
        }
        mappings.push({
          displayStart: displayStart,
          displayEnd: out.length,
          sourceText: formatInlineCodeQuoteSource(sp.text)
        });
      }
    } else {
      out += sp.text;
    }
  }
  return {
    text: out,
    mappings: mappings !== null ? mappings : EMPTY_QUOTE_MAPPINGS
  };
}

/**
 * Resolves a user text-selection range `[start, end)` on `renderedPlainText` back to original
 * quotable source text, substituting any complex-formula capsule (`'\u202F公式\u202F'`) with its
 * original LaTeX TeX source and any inline-code pill with clean Markdown `` `code` `` (P1-10, M2 #8).
 */
export function extractQuotedSourceText(
  renderedText: string,
  mappings: RenderedQuoteRangeMapping[],
  rawStart: number,
  rawEnd: number
): string {
  const s = Math.max(0, Math.min(rawStart, rawEnd));
  const e = Math.min(renderedText.length, Math.max(rawStart, rawEnd));
  const useStart = e > s ? s : 0;
  const useEnd = e > s ? e : renderedText.length;
  if (mappings.length === 0) {
    return renderedText.substring(useStart, useEnd).trim();
  }
  let out = '';
  let cursor = useStart;
  for (let i = 0; i < mappings.length; i++) {
    const m = mappings[i];
    if (m.displayEnd <= useStart || m.displayStart >= useEnd) {
      continue;
    }
    if (m.displayStart > cursor) {
      out += renderedText.substring(cursor, Math.min(m.displayStart, useEnd));
    }
    out += m.sourceText;
    cursor = Math.max(cursor, Math.min(m.displayEnd, useEnd));
  }
  if (cursor < useEnd) {
    out += renderedText.substring(cursor, useEnd);
  }
  return out.trim();
}

@ObservedV2
export class OrbitTableRowModel {
  readonly rowKey: string;
  @Trace cells: string[] = [];
  @Trace cellSpans: InlineSpanDto[][] = [];
  @Trace version: number = 0;

  constructor(rowKey: string, cells: string[], cellSpans?: InlineSpanDto[][]) {
    this.rowKey = rowKey;
    this.cells = cells.slice();
    this.cellSpans = cellSpans !== undefined ? cellSpans : [];
  }

  public patchCells(nextCells: string[], nextCellSpans?: InlineSpanDto[][]): boolean {
    const incomingSpans = nextCellSpans !== undefined ? nextCellSpans : [];
    let changed = nextCells.length !== this.cells.length || incomingSpans.length !== this.cellSpans.length;
    if (!changed) {
      for (let i = 0; i < nextCells.length; i++) {
        if (this.cells[i] !== nextCells[i]) {
          changed = true;
          break;
        }
      }
    }
    if (!changed && incomingSpans.length > 0) {
      for (let i = 0; i < incomingSpans.length; i++) {
        const prevCell = this.cellSpans[i];
        const nextCell = incomingSpans[i];
        if (prevCell.length !== nextCell.length) {
          changed = true;
          break;
        }
        for (let j = 0; j < nextCell.length; j++) {
          if (!inlineSpanDtoEqual(prevCell[j], nextCell[j])) {
            changed = true;
            break;
          }
        }
        if (changed) {
          break;
        }
      }
    }
    if (!changed) {
      return false;
    }
    this.cells = nextCells.slice();
    this.cellSpans = incomingSpans;
    this.version += 1;
    return true;
  }
}

export interface PermissionDiffPreviewLine {
  key: string;
  kind: string; // 'added' | 'removed' | 'hunk' | 'context'
  text: string;
}

export interface PermissionDiffPreviewData {
  filePath: string;
  totalLines: number;
  lines: PermissionDiffPreviewLine[];
}

function buildPermissionDiffPreviewFromDto(dto: TimelineItemDto): PermissionDiffPreviewData | null {
  if (dto.item_type !== 'permission_request') {
    return null;
  }
  const lines: PermissionDiffPreviewLine[] = [];
  let filePath = '';
  const diffFiles = dto.diff_files ?? [];
  if (diffFiles.length > 0) {
    filePath = diffFiles[0].path;
    for (let fIdx = 0; fIdx < diffFiles.length; fIdx++) {
      const df = diffFiles[fIdx];
      if (diffFiles.length > 1) {
        lines.push({
          key: `pfh_${fIdx}_${df.path}`,
          kind: 'hunk',
          text: `--- ${df.path}`
        });
      }
      for (let lIdx = 0; lIdx < df.lines.length; lIdx++) {
        const dl = df.lines[lIdx];
        const kind = dl.kind === 'added' || dl.kind === 'add'
          ? 'added'
          : dl.kind === 'removed' || dl.kind === 'remove'
            ? 'removed'
            : (dl.kind === 'hunk_header' || dl.kind === 'meta')
              ? 'hunk'
              : 'context';
        const prefix = kind === 'added' ? '+ ' : kind === 'removed' ? '- ' : kind === 'hunk' ? '' : '  ';
        lines.push({
          key: `pdl_${fIdx}_${lIdx}`,
          kind: kind,
          text: `${prefix}${dl.content}`
        });
      }
    }
  } else if (
    dto.detail !== undefined &&
    dto.detail !== null &&
    dto.detail.unified_diff !== undefined &&
    dto.detail.unified_diff !== null &&
    dto.detail.unified_diff.trim().length > 0
  ) {
    filePath = dto.detail.path ?? '';
    const rawLines = dto.detail.unified_diff.split('\n');
    for (let i = 0; i < rawLines.length; i++) {
      const ln = rawLines[i];
      let kind = 'context';
      if (ln.startsWith('+++') || ln.startsWith('---') || ln.startsWith('@@')) {
        kind = 'hunk';
      } else if (ln.startsWith('+')) {
        kind = 'added';
      } else if (ln.startsWith('-')) {
        kind = 'removed';
      }
      lines.push({
        key: `pud_${i}`,
        kind: kind,
        text: ln
      });
    }
  }
  if (lines.length === 0) {
    return null;
  }
  return {
    filePath: filePath,
    totalLines: lines.length,
    lines: lines
  };
}

function stringArrayEqual(a: string[], b: string[]): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

function promptBadgesEqual(a: PromptBadgeDto[], b: PromptBadgeDto[]): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (
      a[i].kind !== b[i].kind ||
      a[i].label !== b[i].label ||
      (a[i].path ?? null) !== (b[i].path ?? null)
    ) {
      return false;
    }
  }
  return true;
}

function toolDetailEqual(a: ToolCallDetailDto | null, b: ToolCallDetailDto | null): boolean {
  if (a === b) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.kind === b.kind &&
    a.command === b.command &&
    (a.cwd ?? null) === (b.cwd ?? null) &&
    (a.exit_code ?? null) === (b.exit_code ?? null) &&
    (a.output_preview ?? null) === (b.output_preview ?? null) &&
    a.path === b.path &&
    (a.start_line ?? null) === (b.start_line ?? null) &&
    (a.end_line ?? null) === (b.end_line ?? null) &&
    (a.unified_diff ?? null) === (b.unified_diff ?? null) &&
    a.query === b.query &&
    (a.scope ?? null) === (b.scope ?? null) &&
    (a.child_agent_id ?? null) === (b.child_agent_id ?? null) &&
    a.role === b.role &&
    a.prompt_preview === b.prompt_preview &&
    a.tool_name === b.tool_name &&
    a.arguments_json === b.arguments_json
  );
}

function stepDescriptorEqual(
  a: ToolStepDescriptorDto | null,
  b: ToolStepDescriptorDto | null
): boolean {
  if (a === b) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.kind === b.kind &&
    a.icon_kind === b.icon_kind &&
    a.verb === b.verb &&
    a.target === b.target &&
    a.secondary_meta === b.secondary_meta &&
    a.open_path === b.open_path &&
    a.additions === b.additions &&
    a.deletions === b.deletions &&
    a.exit_code === b.exit_code &&
    a.is_running === b.is_running &&
    a.is_failed === b.is_failed &&
    a.is_denied === b.is_denied &&
    a.has_expandable_detail === b.has_expandable_detail
  );
}

function diffFilesEqual(a: DiffFileDto[], b: DiffFileDto[]): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    const fa = a[i];
    const fb = b[i];
    if (
      fa.path !== fb.path ||
      fa.additions !== fb.additions ||
      fa.deletions !== fb.deletions ||
      fa.lines.length !== fb.lines.length
    ) {
      return false;
    }
    for (let j = 0; j < fa.lines.length; j++) {
      const la = fa.lines[j];
      const lb = fb.lines[j];
      if (
        la.kind !== lb.kind ||
        la.old_line !== lb.old_line ||
        la.new_line !== lb.new_line ||
        la.content !== lb.content
      ) {
        return false;
      }
    }
  }
  return true;
}

function questionsEqual(a: QuestionItemDto[], b: QuestionItemDto[]): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    const qa = a[i];
    const qb = b[i];
    if (
      qa.id !== qb.id ||
      qa.header !== qb.header ||
      qa.question !== qb.question ||
      qa.is_multi_select !== qb.is_multi_select ||
      !stringArrayEqual(qa.options, qb.options)
    ) {
      return false;
    }
  }
  return true;
}

function permissionContextEqual(
  a: PermissionCheckpointRefDto | null,
  b: PermissionCheckpointRefDto | null
): boolean {
  if (a === b) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.agent_id === b.agent_id &&
    (a.host_id ?? null) === (b.host_id ?? null) &&
    a.request_id === b.request_id &&
    a.title === b.title &&
    toolDetailEqual(a.detail, b.detail) &&
    stringArrayEqual(a.allowed_decisions, b.allowed_decisions)
  );
}

function guardianAssessmentEqual(
  a: GuardianAssessmentDto | null,
  b: GuardianAssessmentDto | null
): boolean {
  if (a === b) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.risk_level === b.risk_level &&
    a.decision === b.decision &&
    a.confidence === b.confidence &&
    a.classifier_tier === b.classifier_tier &&
    a.reason === b.reason &&
    a.latency_ms === b.latency_ms &&
    stringArrayEqual(a.signals, b.signals)
  );
}

function foldHintsEqual(a: TurnFoldHintDto | null, b: TurnFoldHintDto | null): boolean {
  if (a === null && b === null) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.threshold === b.threshold &&
    a.recent_visible === b.recent_visible &&
    a.hidden_count === b.hidden_count &&
    a.is_worked_only_foldable === b.is_worked_only_foldable &&
    a.trailing_failure_start === b.trailing_failure_start
  );
}

function computeDiffFilesQuickSig(files: DiffFileDto[] | undefined): string {
  if (files === undefined || files.length === 0) {
    return '';
  }
  let sig = `${files.length}`;
  for (let i = 0; i < files.length; i++) {
    const f = files[i];
    const lc = f.lines.length;
    const first = lc > 0 ? f.lines[0].content : '';
    const last = lc > 1 ? f.lines[lc - 1].content : '';
    sig += `|${f.path}:${f.additions}:${f.deletions}:${lc}:${first.length}:${last.length}`;
  }
  return sig;
}

function computeToolDetailQuickSig(d: ToolCallDetailDto | null | undefined): string {
  if (d === undefined || d === null) {
    return '';
  }
  const out = d.output_preview ?? '';
  const diff = d.unified_diff ?? '';
  const prompt = d.prompt_preview ?? '';
  const args = d.arguments_json ?? '';
  return `${d.kind}|${d.command ?? ''}|${d.path ?? ''}|${d.exit_code ?? ''}|${d.query ?? ''}|${d.tool_name ?? ''}|${d.child_agent_id ?? ''}|${out.length}|${diff.length}|${prompt.length}|${args.length}`;
}

function computeStepDescQuickSig(s: ToolStepDescriptorDto | null | undefined): string {
  if (s === undefined || s === null) {
    return '';
  }
  return `${s.kind}|${s.icon_kind}|${s.verb}|${s.target}|${s.secondary_meta ?? ''}|${s.additions ?? ''}|${s.deletions ?? ''}|${s.exit_code ?? ''}|${s.is_running ? 1 : 0}${s.is_failed ? 1 : 0}${s.is_denied ? 1 : 0}${s.has_expandable_detail ? 1 : 0}`;
}

@ObservedV2
export class OrbitRichBlockModel {
  readonly blockKey: string;
  @Trace kind: string = '';
  @Trace level: number = 0;
  // Array payloads are kept plain (non-`@Trace`) to eliminate 8 ArkUI V2 `ArrayProxy` wrappers
  // per markdown block; every consumer tracks `@Trace blockVersion` / `@Trace tableContentVersion`.
  spans: OrbitInlineSpanModel[] = EMPTY_INLINE_SPAN_MODELS;
  @Trace plainText: string = '';
  @Trace renderedPlainText: string = '';
  @Trace language: string = '';
  @Trace rawCode: string = '';
  rawCodeLines: string[] = EMPTY_STRINGS;
  codeLines: HighlightedLineDto[] = EMPTY_HIGHLIGHTED_LINES;
  @Trace diagramKind: string = '';
  @Trace ordered: boolean = false;
  @Trace listIndex: number = 0;
  @Trace depth: number = 0;
  tableAlignments: string[] = EMPTY_STRINGS;
  tableHeaderTexts: string[] = EMPTY_STRINGS;
  tableRowTexts: string[][] = EMPTY_STRING_ROWS;
  tableRowModels: OrbitTableRowModel[] = EMPTY_TABLE_ROW_MODELS;
  @Trace tableContentVersion: number = 0;
  renderedQuoteMappings: RenderedQuoteRangeMapping[] = EMPTY_QUOTE_MAPPINGS;
  @Trace mathTex: string = '';
  @Trace mathMl: string = '';
  @Trace mathUnicode: string = '';
  @Trace mediaUrl: string = '';
  @Trace mediaAlt: string = '';
  @Trace mediaKind: string = '';
  @Trace checked: boolean | null = null;
  @Trace isPlainSingleSpan: boolean = false;
  @Trace blockVersion: number = 0;
  contentSig: string = '';
  rawContentHash: string = '';
  tableHeaderSpans: InlineSpanDto[][] = EMPTY_HEADER_SPANS;
  cachedTableColWidthsKey: string = '';
  cachedTableNaturalWidths: number[] = [];

  constructor(blockKey: string, dto: RichBlockDto) {
    this.blockKey = blockKey;
    this.patchFromDto(dto);
  }

  /**
   * Patches this block in place from `dto`.
   * Returns `true` iff fields affecting flattened `OrbitStageRow` classification or block-gap
   * geometry (`kind`, heading `level`, `diagramKind`, `isPlainSingleSpan`) changed.
   */
  public patchFromDto(dto: RichBlockDto): boolean {
    const nextSig = computeRichBlockContentSig(dto);
    if (nextSig === this.contentSig && this.contentSig.length > 0) {
      return false;
    }
    this.contentSig = nextSig;
    this.rawContentHash = dto.content_hash ?? '';
    let structureChanged = this.blockVersion === 0;

    if (this.kind !== dto.kind) {
      this.kind = dto.kind;
      structureChanged = true;
    }
    const nextLevel = dto.level ?? 0;
    if (this.level !== nextLevel) {
      if (dto.kind === 'heading' && (this.level <= 2) !== (nextLevel <= 2)) {
        structureChanged = true;
      }
      this.level = nextLevel;
    }
    const nextLang = dto.language ?? '';
    if (this.language !== nextLang) {
      this.language = nextLang;
    }
    const incomingCodeLines = dto.lines;
    const hasIncomingCodeLines = incomingCodeLines !== undefined && incomingCodeLines.length > 0;
    const prevCode = this.rawCode;
    const nextCode = dto.raw_code ?? '';
    const needsRawCodeLines =
      dto.kind === 'code_block' && !hasIncomingCodeLines && nextCode.length > 0;
    if (prevCode !== nextCode) {
      this.rawCode = nextCode;
      if (needsRawCodeLines) {
        if (
          prevCode.length > 0 &&
          this.rawCodeLines.length > 0 &&
          this.rawCodeLines !== EMPTY_STRINGS &&
          nextCode.length > prevCode.length &&
          nextCode.startsWith(prevCode)
        ) {
          // Incremental O(delta) append for streaming code blocks instead of O(L^2) full split.
          const appended = nextCode.substring(prevCode.length);
          const lastIdx = this.rawCodeLines.length - 1;
          if (appended.indexOf('\n') < 0) {
            this.rawCodeLines[lastIdx] = `${this.rawCodeLines[lastIdx]}${appended}`;
          } else {
            const appendedLines = appended.split('\n');
            this.rawCodeLines[lastIdx] = `${this.rawCodeLines[lastIdx]}${appendedLines[0]}`;
            if (appendedLines.length === 2) {
              this.rawCodeLines.push(appendedLines[1]);
            } else {
              pushAllChunked<string>(this.rawCodeLines, appendedLines.slice(1));
            }
          }
        } else {
          this.rawCodeLines = nextCode.split('\n');
        }
      } else if (this.rawCodeLines.length > 0) {
        this.rawCodeLines = EMPTY_STRINGS;
      }
    } else if (needsRawCodeLines && this.rawCodeLines.length === 0) {
      this.rawCodeLines = nextCode.split('\n');
    } else if (!needsRawCodeLines && this.rawCodeLines.length > 0) {
      this.rawCodeLines = EMPTY_STRINGS;
    }
    const nextDiagram = dto.diagram_kind ?? '';
    if (this.diagramKind !== nextDiagram) {
      this.diagramKind = nextDiagram;
      structureChanged = true;
    }
    if (hasIncomingCodeLines) {
      this.codeLines = incomingCodeLines as HighlightedLineDto[];
    } else if (this.codeLines.length > 0) {
      this.codeLines = EMPTY_HIGHLIGHTED_LINES;
    }
    const nextOrdered = dto.ordered === true;
    if (this.ordered !== nextOrdered) {
      this.ordered = nextOrdered;
    }
    const nextIndex = dto.index ?? 0;
    if (this.listIndex !== nextIndex) {
      this.listIndex = nextIndex;
    }
    const nextDepth = dto.depth ?? 0;
    if (this.depth !== nextDepth) {
      this.depth = nextDepth;
    }
    const nextChecked = dto.checked !== undefined ? dto.checked : null;
    if (this.checked !== nextChecked) {
      this.checked = nextChecked;
    }
    const nextMathTex = dto.tex ?? '';
    if (this.mathTex !== nextMathTex) {
      this.mathTex = nextMathTex;
    }
    const nextMathMl = dto.math_ml ?? '';
    if (this.mathMl !== nextMathMl) {
      this.mathMl = nextMathMl;
    }
    const nextMathUni = dto.unicode_fallback ?? '';
    if (this.mathUnicode !== nextMathUni) {
      this.mathUnicode = nextMathUni;
    }
    const nextMediaUrl = dto.url ?? '';
    if (this.mediaUrl !== nextMediaUrl) {
      this.mediaUrl = nextMediaUrl;
    }
    const nextMediaAlt = dto.alt ?? '';
    if (this.mediaAlt !== nextMediaAlt) {
      this.mediaAlt = nextMediaAlt;
    }
    const nextMediaKind = dto.media_kind ?? '';
    if (this.mediaKind !== nextMediaKind) {
      this.mediaKind = nextMediaKind;
    }
    if (dto.kind === 'table') {
      const nextAlignments = dto.alignments ?? EMPTY_STRINGS;
      const tableHeaders = normalizeTableHeaders(dto.headers);
      const tableRows = normalizeTableRows(dto.rows);
      const nextHeaderTexts = tableHeadersToStrings(tableHeaders);
      const nextHeaderSpans: InlineSpanDto[][] = [];
      for (let h = 0; h < tableHeaders.length; h++) {
        nextHeaderSpans.push(tableHeaders[h].spans);
      }
      const nextRowTexts = tableRowsToStrings(tableRows);
      const headersOrAlignChanged =
        !stringArrayEqual(this.tableAlignments, nextAlignments) ||
        !stringArrayEqual(this.tableHeaderTexts, nextHeaderTexts) ||
        !tableCellSpanListsEqual(this.tableHeaderSpans, nextHeaderSpans);
      if (!stringArrayEqual(this.tableAlignments, nextAlignments)) {
        this.tableAlignments = nextAlignments;
      }
      this.tableHeaderSpans = nextHeaderSpans;
      this.tableHeaderTexts = nextHeaderTexts;
      this.tableRowTexts = nextRowTexts;
      const prevModels = this.tableRowModels;
      const prevRowModelCount = prevModels.length;
      let tableMutated = prevRowModelCount !== nextRowTexts.length;
      const lengthChanged = prevRowModelCount !== nextRowTexts.length;
      const nextModels: OrbitTableRowModel[] = lengthChanged
        ? []
        : (prevModels === EMPTY_TABLE_ROW_MODELS ? [] : prevModels);
      for (let r = 0; r < nextRowTexts.length; r++) {
        const rowCells = nextRowTexts[r];
        const rowCellSpans: InlineSpanDto[][] = [];
        if (r < tableRows.length) {
          const dtoCells = tableRows[r].cells;
          for (let c = 0; c < dtoCells.length; c++) {
            rowCellSpans.push(dtoCells[c].spans);
          }
        }
        if (r < prevRowModelCount) {
          const existing = prevModels[r];
          if (existing.patchCells(rowCells, rowCellSpans)) {
            tableMutated = true;
          }
          if (lengthChanged) {
            nextModels.push(existing);
          }
        } else {
          nextModels.push(new OrbitTableRowModel(`${this.blockKey}:tr_${r}`, rowCells, rowCellSpans));
          tableMutated = true;
        }
      }
      if (nextModels !== this.tableRowModels) {
        this.tableRowModels = nextModels.length > 0 ? nextModels : EMPTY_TABLE_ROW_MODELS;
      }
      if (tableMutated || headersOrAlignChanged || this.tableContentVersion === 0) {
        this.tableContentVersion += 1;
        this.cachedTableColWidthsKey = '';
        this.cachedTableNaturalWidths = [];
      }
    } else if (
      this.tableRowModels.length > 0 ||
      this.tableHeaderTexts.length > 0 ||
      this.tableHeaderSpans.length > 0
    ) {
      this.tableAlignments = EMPTY_STRINGS;
      this.tableHeaderSpans = EMPTY_HEADER_SPANS;
      this.tableHeaderTexts = EMPTY_STRINGS;
      this.tableRowTexts = EMPTY_STRING_ROWS;
      this.tableRowModels = EMPTY_TABLE_ROW_MODELS;
      this.cachedTableColWidthsKey = '';
      this.cachedTableNaturalWidths = [];
    }

    const incomingSpans = dto.spans;
    const incomingSpanLen = incomingSpans !== undefined ? incomingSpans.length : 0;
    const nextPlain = incomingSpanLen > 0
      ? spansToPlainText(incomingSpans)
      : (dto.raw_code ?? dto.tex ?? '');
    if (this.plainText !== nextPlain) {
      this.plainText = nextPlain;
    }
    let nextIsPlainSingle = false;
    if (incomingSpanLen === 1 && incomingSpans !== undefined) {
      const only = incomingSpans[0];
      const hasMath =
        (only.math_ml !== undefined && only.math_ml !== null && only.math_ml.length > 0) ||
        (only.math_unicode !== undefined && only.math_unicode !== null && only.math_unicode.length > 0) ||
        only.math_complex === true;
      nextIsPlainSingle =
        !only.bold &&
        !only.italic &&
        !only.strikethrough &&
        !only.inline_code &&
        (only.link_url === null || only.link_url.length === 0) &&
        !hasMath;
    }
    if (this.isPlainSingleSpan !== nextIsPlainSingle) {
      this.isPlainSingleSpan = nextIsPlainSingle;
      structureChanged = true;
    }
    if (nextIsPlainSingle || incomingSpanLen === 0 || incomingSpans === undefined) {
      if (this.renderedPlainText !== nextPlain) {
        this.renderedPlainText = nextPlain;
      }
      if (this.renderedQuoteMappings.length > 0) {
        this.renderedQuoteMappings = EMPTY_QUOTE_MAPPINGS;
      }
      // Plain single-span blocks and zero-span blocks (code/table/math_block/hr) do not use
      // `OrbitInlineSpanModel` objects or inline math capsule resolution.
      if (this.spans.length > 0) {
        this.spans = EMPTY_INLINE_SPAN_MODELS;
      }
    } else {
      let mathCapsulePiece = '';
      for (let i = 0; i < incomingSpanLen; i++) {
        if (incomingSpans[i].math_complex === true) {
          mathCapsulePiece = resolveInlineMathCapsulePiece();
          break;
        }
      }
      const renderedRes = buildRenderedPlainTextWithMappings(dto, mathCapsulePiece);
      if (this.renderedPlainText !== renderedRes.text) {
        this.renderedPlainText = renderedRes.text;
      }
      if (!quoteMappingsEqual(this.renderedQuoteMappings, renderedRes.mappings)) {
        this.renderedQuoteMappings =
          renderedRes.mappings.length === 0 ? EMPTY_QUOTE_MAPPINGS : renderedRes.mappings;
      }
      if (this.spans === EMPTY_INLINE_SPAN_MODELS) {
        const nextSpans: OrbitInlineSpanModel[] = [];
        for (let i = 0; i < incomingSpanLen; i++) {
          nextSpans.push(
            new OrbitInlineSpanModel(`${this.blockKey}:sp#${i}`, incomingSpans[i], mathCapsulePiece)
          );
        }
        this.spans = nextSpans;
      } else {
        const prevSpanCount = this.spans.length;
        let addedSpans: OrbitInlineSpanModel[] | null = null;
        for (let i = 0; i < incomingSpanLen; i++) {
          const spDto = incomingSpans[i];
          if (i < prevSpanCount) {
            this.spans[i].patchFromDto(spDto, mathCapsulePiece);
          } else {
            if (addedSpans === null) {
              addedSpans = [];
            }
            addedSpans.push(
              new OrbitInlineSpanModel(`${this.blockKey}:sp#${i}`, spDto, mathCapsulePiece)
            );
          }
        }
        if (addedSpans !== null) {
          pushAllChunked<OrbitInlineSpanModel>(this.spans, addedSpans);
        } else if (prevSpanCount > incomingSpanLen) {
          this.spans.splice(incomingSpanLen, prevSpanCount - incomingSpanLen);
        }
      }
    }
    this.blockVersion += 1;
    return structureChanged;
  }
}

@ObservedV2
export class OrbitCompactionModel {
  readonly compactionKey: string;
  @Trace seq: number = 0;
  @Trace label: string = '';

  constructor(dto: TurnCompactionItemDto) {
    this.compactionKey = `compaction:${dto.seq}`;
    this.patchFromDto(dto);
  }

  public patchFromDto(dto: TurnCompactionItemDto): boolean {
    let labelChanged = false;
    if (this.seq !== dto.seq) {
      this.seq = dto.seq;
    }
    if (this.label !== dto.label) {
      this.label = dto.label;
      labelChanged = true;
    }
    return labelChanged;
  }
}

@ObservedV2
export class OrbitTimelineItemModel {
  readonly itemKey: string;
  @Trace itemType: string = '';
  @Trace seq: number = 0;
  @Trace status: string = '';
  @Trace title: string = '';
  @Trace detailExpanded: boolean = false;
  @Trace userDetailExpandState: number = 0; // 0 = auto, 1 = expanded, -1 = collapsed
  @Trace promptExpanded: boolean = false;
  @Trace blocks: OrbitRichBlockModel[] = [];
  @Trace rawText: string = '';
  @Trace displayText: string = '';
  @Trace slashDirective: string = '';
  @Trace isAgentMessage: boolean = false;
  @Trace agentVisibility: string = '';
  @Trace cleanText: string = '';
  @Trace sourceAgentId: string = '';
  @Trace sourceHostId: string = '';
  @Trace sourceTitle: string = '';
  @Trace displaySourceAgentId: string = '';
  @Trace displaySourceHostId: string = '';
  @Trace displaySourceTitle: string = '';
  @Trace displayEvent: string = '';
  @Trace deliveryStatus: string = '';
  @Trace permissionContext: PermissionCheckpointRefDto | null = null;
  @Trace guardianAssessment: GuardianAssessmentDto | null = null;
  @Trace startedAtMs: number = 0;
  @Trace durationMs: number = 0;
  @Trace callId: string = '';
  @Trace requestId: string = '';
  @Trace streaming: boolean = false;
  @Trace level: string = '';
  @Trace message: string = '';
  @Trace kind: string = '';
  @Trace badges: PromptBadgeDto[] = [];
  @Trace inferredBadges: PromptBadgeDto[] = [];
  @Trace detail: ToolCallDetailDto | null = null;
  @Trace stepDescriptor: ToolStepDescriptorDto | null = null;
  @Trace diffFiles: DiffFileDto[] = [];
  @Trace allowedDecisions: string[] = [];
  @Trace questions: QuestionItemDto[] = [];
  @Trace permissionDiffPreview: PermissionDiffPreviewData | null = null;
  @Trace isTrailingFailure: boolean = false;
  @Trace isActiveThinking: boolean = false;
  /** Internal monotonic token for zero-Set item deduplication inside `OrbitStageTurnModel.patchFromDto`. */
  lastTurnPatchToken: number = 0;
  /** Set during `patchFromDto` when `seq` or `rawText` changed (settled footer/fork metadata). */
  lastPatchMetaChanged: boolean = false;

  // Non-reactive settled-item mirrors for O(1) unchanged-item short-circuiting during live tail
  // streaming & boundary turn merge (avoids 41 `@Trace` getter traps + O(lines) diff scans).
  private plainItemType: string = '';
  private plainSeq: number = 0;
  private plainStatus: string = '';
  private plainTitle: string = '';
  private plainRawText: string = '';
  private plainDisplayText: string = '';
  private plainSlashDirective: string = '';
  private plainLevel: string = '';
  private plainStreaming: boolean = false;
  private plainStartedAtMs: number = 0;
  private plainDispatchedMs: number = 0;
  private plainSettledMs: number = 0;
  private plainBadgeCount: number = 0;
  private plainInferredBadgeCount: number = 0;
  private plainDetailSig: string = '';
  private plainStepDescSig: string = '';
  private plainDiffSig: string = '';

  private blockByKey: Map<string, OrbitRichBlockModel> = new Map<string, OrbitRichBlockModel>();

  constructor(dto: TimelineItemDto) {
    this.itemKey = deriveTimelineItemKey(dto);
    this.patchFromDto(dto);
  }

  private matchesSettledFastPath(dto: TimelineItemDto): boolean {
    if (this.plainItemType.length === 0 || this.plainItemType !== dto.item_type) {
      return false;
    }
    const kind = dto.item_type;
    if (
      kind !== 'tool_call' &&
      kind !== 'assistant_thinking' &&
      kind !== 'assistant_message' &&
      kind !== 'user_prompt' &&
      kind !== 'notice'
    ) {
      return false;
    }
    if (this.plainStreaming || dto.streaming === true || this.plainSeq !== dto.seq) {
      return false;
    }
    const nextStatus = dto.status ?? '';
    if (this.plainStatus !== nextStatus) {
      return false;
    }
    const nextRawText = dto.text ?? dto.message ?? '';
    if (this.plainRawText !== nextRawText) {
      return false;
    }
    const nextTitle = dto.title ?? dto.summary_title ?? '';
    if (this.plainTitle !== nextTitle) {
      return false;
    }
    if (
      this.plainStartedAtMs !== (dto.timestamp_ms ?? 0) ||
      this.plainDispatchedMs !== (dto.dispatched_at_ms ?? 0) ||
      this.plainSettledMs !== (dto.settled_at_ms ?? 0)
    ) {
      return false;
    }
    if (kind === 'tool_call') {
      if (nextStatus !== 'completed' && nextStatus !== 'failed' && nextStatus !== 'denied') {
        return false;
      }
      if (dto.step_descriptor !== undefined && dto.step_descriptor !== null && dto.step_descriptor.is_running) {
        return false;
      }
      if (
        computeStepDescQuickSig(dto.step_descriptor) !== this.plainStepDescSig ||
        computeToolDetailQuickSig(dto.detail) !== this.plainDetailSig ||
        computeDiffFilesQuickSig(dto.diff_files) !== this.plainDiffSig
      ) {
        return false;
      }
      return true;
    }
    if (kind === 'assistant_message') {
      const incomingBlocks = dto.blocks;
      const incomingLen = incomingBlocks !== undefined ? incomingBlocks.length : 0;
      const existingBlocks = this.blocks;
      if (incomingLen !== existingBlocks.length) {
        return false;
      }
      if (incomingBlocks !== undefined) {
        for (let i = 0; i < incomingLen; i++) {
          const hash = incomingBlocks[i].content_hash;
          if (hash === undefined || hash.length === 0 || existingBlocks[i].rawContentHash !== hash) {
            return false;
          }
        }
      }
      return true;
    }
    if (kind === 'user_prompt') {
      const nextDisplayText = dto.display_text !== undefined ? dto.display_text : nextRawText;
      return (
        this.plainDisplayText === nextDisplayText &&
        this.plainSlashDirective === (dto.slash_directive ?? '') &&
        this.plainBadgeCount === (dto.badges !== undefined ? dto.badges.length : 0) &&
        this.plainInferredBadgeCount === (dto.inferred_badges !== undefined ? dto.inferred_badges.length : 0)
      );
    }
    if (kind === 'notice') {
      return this.plainLevel === (dto.level ?? '');
    }
    // `assistant_thinking`: rawText/title/seq/timestamps/streaming already verified equal.
    return true;
  }

  /**
   * Patches this timeline item in place from `dto` while preserving user expand state
   * (`detailExpanded`, `userDetailExpandState`, `promptExpanded`) across live updates and row recycling.
   * Returns `true` iff fields affecting flattened `OrbitStageRow` structure changed.
   */
  public patchFromDto(dto: TimelineItemDto): boolean {
    if (this.matchesSettledFastPath(dto)) {
      this.lastPatchMetaChanged = false;
      return false;
    }
    const prevItemType = this.plainItemType;
    const prevSeq = this.plainSeq;
    const prevStatus = this.plainStatus;
    const prevRawText = this.plainRawText;
    const prevVisibility = this.agentVisibility;
    const prevLevel = this.plainLevel;
    const prevDescRunning = this.stepDescriptor !== null && this.stepDescriptor.is_running;
    let structureChanged = prevItemType.length === 0;

    if (this.itemType !== dto.item_type) {
      this.itemType = dto.item_type;
      structureChanged = true;
    }
    if (this.seq !== dto.seq) {
      this.seq = dto.seq;
    }
    const nextStatus = dto.status ?? '';
    if (this.status !== nextStatus) {
      this.status = nextStatus;
      if (dto.item_type === 'tool_call') {
        structureChanged = true;
      }
    }
    const nextTitle = dto.title ?? dto.summary_title ?? '';
    if (this.title !== nextTitle) {
      this.title = nextTitle;
    }
    const nextRawText = dto.text ?? dto.message ?? '';
    if (this.rawText !== nextRawText) {
      this.rawText = nextRawText;
    }
    const nextDisplayText = dto.display_text !== undefined ? dto.display_text : nextRawText;
    if (this.displayText !== nextDisplayText) {
      this.displayText = nextDisplayText;
    }
    const nextSlashDirective = dto.slash_directive ?? '';
    if (this.slashDirective !== nextSlashDirective) {
      this.slashDirective = nextSlashDirective;
    }
    const nextIsAgentMsg = dto.item_type === 'agent_message';
    if (this.isAgentMessage !== nextIsAgentMsg) {
      this.isAgentMessage = nextIsAgentMsg;
    }
    const nextVisibility = dto.visibility ?? (nextIsAgentMsg ? 'inline_card' : '');
    if (this.agentVisibility !== nextVisibility) {
      this.agentVisibility = nextVisibility;
    }
    const nextCleanText = dto.clean_text ?? '';
    if (this.cleanText !== nextCleanText) {
      this.cleanText = nextCleanText;
    }
    const nextPermCtx = dto.permission_context ?? null;
    if (!permissionContextEqual(this.permissionContext, nextPermCtx)) {
      this.permissionContext = nextPermCtx;
    }
    const nextGuardian = dto.guardian_assessment ?? null;
    if (!guardianAssessmentEqual(this.guardianAssessment, nextGuardian)) {
      this.guardianAssessment = nextGuardian;
    }
    const nextSourceAgentId = dto.source_agent_id ?? '';
    if (this.sourceAgentId !== nextSourceAgentId) {
      this.sourceAgentId = nextSourceAgentId;
    }
    const nextSourceHostId = dto.source_host_id ?? '';
    if (this.sourceHostId !== nextSourceHostId) {
      this.sourceHostId = nextSourceHostId;
    }
    const nextSourceTitle = dto.source_title ?? '';
    if (this.sourceTitle !== nextSourceTitle) {
      this.sourceTitle = nextSourceTitle;
    }
    const nextDisplaySourceAgentId = dto.display_source_agent_id ?? nextSourceAgentId;
    if (this.displaySourceAgentId !== nextDisplaySourceAgentId) {
      this.displaySourceAgentId = nextDisplaySourceAgentId;
    }
    const nextDisplaySourceHostId = dto.display_source_host_id ?? nextSourceHostId;
    if (this.displaySourceHostId !== nextDisplaySourceHostId) {
      this.displaySourceHostId = nextDisplaySourceHostId;
    }
    const nextDisplaySourceTitle = dto.display_source_title ?? nextSourceTitle;
    if (this.displaySourceTitle !== nextDisplaySourceTitle) {
      this.displaySourceTitle = nextDisplaySourceTitle;
    }
    const nextDisplayEvent = dto.display_event ?? (dto.event ?? '');
    if (this.displayEvent !== nextDisplayEvent) {
      this.displayEvent = nextDisplayEvent;
    }
    const nextDeliveryStatus = dto.delivery_status ?? '';
    if (this.deliveryStatus !== nextDeliveryStatus) {
      this.deliveryStatus = nextDeliveryStatus;
    }
    const nextStartedAtMs = dto.timestamp_ms ?? 0;
    if (this.startedAtMs !== nextStartedAtMs) {
      this.startedAtMs = nextStartedAtMs;
    }
    const dispatchedMs = dto.dispatched_at_ms ?? 0;
    const settledMs = dto.settled_at_ms ?? 0;
    if (dispatchedMs > 0 && settledMs > dispatchedMs) {
      const nextDurationMs = settledMs - dispatchedMs;
      if (this.durationMs !== nextDurationMs) {
        this.durationMs = nextDurationMs;
      }
    }
    const nextCallId = dto.call_id ?? '';
    if (this.callId !== nextCallId) {
      this.callId = nextCallId;
    }
    const nextRequestId = dto.request_id ?? '';
    if (this.requestId !== nextRequestId) {
      this.requestId = nextRequestId;
    }
    const nextStreaming = dto.streaming === true;
    if (this.streaming !== nextStreaming) {
      this.streaming = nextStreaming;
    }
    const nextLevel = dto.level ?? '';
    if (this.level !== nextLevel) {
      this.level = nextLevel;
    }
    const nextMessage = dto.message ?? '';
    if (this.message !== nextMessage) {
      this.message = nextMessage;
    }
    const nextKind = dto.kind ?? '';
    if (this.kind !== nextKind) {
      this.kind = nextKind;
    }
    if (dto.badges !== undefined) {
      if (!promptBadgesEqual(this.badges, dto.badges)) {
        this.badges = dto.badges;
      }
    } else if (this.badges.length > 0) {
      this.badges = [];
    }
    if (dto.inferred_badges !== undefined) {
      if (!promptBadgesEqual(this.inferredBadges, dto.inferred_badges)) {
        this.inferredBadges = dto.inferred_badges;
      }
    } else if (this.inferredBadges.length > 0) {
      this.inferredBadges = [];
    }
    const prevDetailDiff = this.detail !== null ? (this.detail.unified_diff ?? null) : null;
    const prevDetailPath = this.detail !== null ? (this.detail.path ?? '') : '';
    const nextDetail = dto.detail ?? null;
    if (!toolDetailEqual(this.detail, nextDetail)) {
      this.detail = nextDetail;
    }
    const nextDesc = dto.step_descriptor ?? null;
    if (!stepDescriptorEqual(this.stepDescriptor, nextDesc)) {
      this.stepDescriptor = nextDesc;
    }
    let diffFilesChanged = false;
    if (dto.diff_files !== undefined) {
      if (!diffFilesEqual(this.diffFiles, dto.diff_files)) {
        this.diffFiles = dto.diff_files;
        diffFilesChanged = true;
      }
    } else if (this.diffFiles.length > 0) {
      this.diffFiles = [];
      diffFilesChanged = true;
    }
    if (dto.allowed_decisions !== undefined) {
      if (!stringArrayEqual(this.allowedDecisions, dto.allowed_decisions)) {
        this.allowedDecisions = dto.allowed_decisions;
      }
    } else if (this.allowedDecisions.length > 0) {
      this.allowedDecisions = [];
    }
    if (dto.questions !== undefined) {
      if (!questionsEqual(this.questions, dto.questions)) {
        this.questions = dto.questions;
      }
    } else if (this.questions.length > 0) {
      this.questions = [];
    }
    if (dto.item_type !== 'permission_request') {
      if (this.permissionDiffPreview !== null) {
        this.permissionDiffPreview = null;
      }
    } else {
      const nextDetailDiff = nextDetail !== null ? (nextDetail.unified_diff ?? null) : null;
      const nextDetailPath = nextDetail !== null ? (nextDetail.path ?? '') : '';
      if (
        prevItemType !== 'permission_request' ||
        diffFilesChanged ||
        prevDetailDiff !== nextDetailDiff ||
        prevDetailPath !== nextDetailPath
      ) {
        const nextPreview = buildPermissionDiffPreviewFromDto(dto);
        if (nextPreview !== null || this.permissionDiffPreview !== null) {
          this.permissionDiffPreview = nextPreview;
        }
      }
    }

    // Only `assistant_message` and `agent_message` render parsed `OrbitRichBlockModel[]`;
    // skipping `patchBlocks` for `assistant_thinking`/`tool_call`/`user_prompt`/`notice` avoids
    // constructing hundreds of unused `@ObservedV2` block models inside collapsed step groups.
    const needsRenderedBlocks =
      dto.item_type === 'assistant_message' || dto.item_type === 'agent_message';
    const blocksStructureChanged = needsRenderedBlocks
      ? this.patchBlocks(dto.blocks ?? [])
      : (this.blocks.length > 0 ? this.patchBlocks([]) : false);
    if (blocksStructureChanged) {
      structureChanged = true;
    }
    const nextDescRunning = this.stepDescriptor !== null && this.stepDescriptor.is_running;
    if (dto.item_type === 'tool_call' && prevDescRunning !== nextDescRunning) {
      structureChanged = true;
    }
    if (dto.item_type === 'agent_message' && prevVisibility !== this.agentVisibility) {
      structureChanged = true;
    }
    if (dto.item_type === 'notice' && (prevLevel !== nextLevel || prevRawText !== nextRawText)) {
      structureChanged = true;
    }
    if (dto.item_type === 'assistant_message' && prevRawText !== nextRawText) {
      if (
        this.blocks.length === 0 ||
        (prevRawText.trim().length > 0) !== (nextRawText.trim().length > 0)
      ) {
        structureChanged = true;
      }
    }
    this.plainItemType = dto.item_type;
    this.plainSeq = dto.seq;
    this.plainStatus = nextStatus;
    this.plainTitle = nextTitle;
    this.plainRawText = nextRawText;
    this.plainDisplayText = nextDisplayText;
    this.plainSlashDirective = nextSlashDirective;
    this.plainLevel = nextLevel;
    this.plainStreaming = nextStreaming;
    this.plainStartedAtMs = nextStartedAtMs;
    this.plainDispatchedMs = dispatchedMs;
    this.plainSettledMs = settledMs;
    this.plainBadgeCount = dto.badges !== undefined ? dto.badges.length : 0;
    this.plainInferredBadgeCount = dto.inferred_badges !== undefined ? dto.inferred_badges.length : 0;
    this.plainDetailSig = computeToolDetailQuickSig(nextDetail);
    this.plainStepDescSig = computeStepDescQuickSig(nextDesc);
    this.plainDiffSig = computeDiffFilesQuickSig(dto.diff_files);
    this.lastPatchMetaChanged = prevSeq !== dto.seq || prevRawText !== nextRawText || prevStatus !== nextStatus;
    return structureChanged;
  }

  private patchBlocks(incoming: RichBlockDto[]): boolean {
    if (incoming.length === 0) {
      let changed = false;
      if (this.blocks.length > 0) {
        this.blocks.splice(0, this.blocks.length);
        changed = true;
      }
      if (this.blockByKey.size > 0) {
        this.blockByKey.clear();
      }
      return changed;
    }
    const prevBlockCount = this.blocks.length;
    let addedBlocks: OrbitRichBlockModel[] | null = null;
    let structureChanged = prevBlockCount !== incoming.length;
    for (let i = 0; i < incoming.length; i++) {
      const blkDto = incoming[i];
      const key = deriveRichBlockKey(blkDto, i);
      let model = this.blockByKey.get(key);
      if (model !== undefined) {
        if (model.patchFromDto(blkDto)) {
          structureChanged = true;
        }
      } else {
        model = new OrbitRichBlockModel(key, blkDto);
        this.blockByKey.set(key, model);
        structureChanged = true;
      }
      if (i < prevBlockCount) {
        if (this.blocks[i] !== model) {
          this.blocks[i] = model;
          structureChanged = true;
        }
      } else {
        if (addedBlocks === null) {
          addedBlocks = [];
        }
        addedBlocks.push(model);
      }
    }
    if (addedBlocks !== null) {
      pushAllChunked<OrbitRichBlockModel>(this.blocks, addedBlocks);
    } else if (prevBlockCount > incoming.length) {
      this.blocks.splice(incoming.length, prevBlockCount - incoming.length);
    }
    // `deriveRichBlockKey(dto, i)` embeds `i`, so every slot key is strictly unique;
    // stale entries exist iff `blockByKey.size > incoming.length`.
    if (this.blockByKey.size > incoming.length) {
      const nextKeys: Set<string> = new Set<string>();
      for (let i = 0; i < incoming.length; i++) {
        nextKeys.add(deriveRichBlockKey(incoming[i], i));
      }
      const staleKeys: string[] = [];
      this.blockByKey.forEach((_val: OrbitRichBlockModel, k: string): void => {
        if (!nextKeys.has(k)) {
          staleKeys.push(k);
        }
      });
      for (let i = 0; i < staleKeys.length; i++) {
        this.blockByKey.delete(staleKeys[i]);
      }
    }
    return structureChanged;
  }
}

@ObservedV2
export class OrbitLiveSegmentModel {
  readonly segKey: string;
  @Trace kind: string = '';
  // Plain array replaced by reference on structural mutation (`itemsVersion` tracks updates) so
  // historical collapsed segments avoid ArkUI V2 `ArrayProxy` allocation overhead.
  items: OrbitTimelineItemModel[] = EMPTY_TIMELINE_ITEMS;
  itemsVersion: number = 0;
  @Trace item: OrbitTimelineItemModel | null = null;
  @Trace summary: string = '';
  summaryClauses: WorkSummaryClauseDto[] = [];
  @Trace liveSummaryLabel: string = '';
  @Trace summaryIncludesFailure: boolean = false;
  @Trace actionSteps: number = 0;
  @Trace thoughtCount: number = 0;
  @Trace unrecoveredFailureCount: number = 0;
  @Trace thoughtDurationMs: number = 0;
  @Trace workDurationMs: number = 0;
  @Trace startedAtMs: number = 0;
  @Trace latestActivityMs: number = 0;
  @Trace label: string = '';
  @Trace isRunning: boolean = false;
  @Trace hasFollowingContent: boolean = false;
  @Trace workOrdinal: number = 0;
  @Trace foldHint: TurnFoldHintDto | null = null;
  @Trace stepsExpanded: boolean = false;
  @Trace userStepsExpandState: number = 0; // 0 = auto, 1 = user expanded, -1 = user collapsed
  @Trace earlierStepsRevealed: boolean = false;
  @Trace earlierStepsAnchorSeq: number = -1;

  private itemByKey: Map<string, OrbitTimelineItemModel> = new Map<string, OrbitTimelineItemModel>();

  constructor(
    dto: TurnLiveSegmentDto,
    resolveItem?: (itemDto: TimelineItemDto) => OrbitTimelineItemModel
  ) {
    // Strictly equal to core segment key — never concatenate items.length or running flags.
    this.segKey = dto.key;
    this.patchFromDto(dto, resolveItem);
  }

  public patchFromDto(
    dto: TurnLiveSegmentDto,
    resolveItem?: (itemDto: TimelineItemDto) => OrbitTimelineItemModel
  ): boolean {
    let structureChanged = this.kind.length === 0;
    if (this.kind !== dto.kind) {
      this.kind = dto.kind;
      structureChanged = true;
    }
    const nextSummary = dto.summary?.label ?? '';
    if (this.summary !== nextSummary) {
      this.summary = nextSummary;
      structureChanged = true;
    }
    const nextSummaryClauses = dto.summary?.clauses ?? [];
    if (!workSummaryClausesEqual(this.summaryClauses, nextSummaryClauses)) {
      this.summaryClauses = nextSummaryClauses;
      structureChanged = true;
    }
    const nextLiveSummary = dto.summary?.live_label ?? '';
    if (this.liveSummaryLabel !== nextLiveSummary) {
      this.liveSummaryLabel = nextLiveSummary;
      structureChanged = true;
    }
    const nextIncludesFailure = dto.summary?.label_includes_failure === true;
    if (this.summaryIncludesFailure !== nextIncludesFailure) {
      this.summaryIncludesFailure = nextIncludesFailure;
      structureChanged = true;
    }
    const nextActionSteps = dto.summary?.counts?.action_steps ?? 0;
    if (this.actionSteps !== nextActionSteps) {
      this.actionSteps = nextActionSteps;
      structureChanged = true;
    }
    const nextThoughtCount = dto.summary?.counts?.thought_count ?? 0;
    if (this.thoughtCount !== nextThoughtCount) {
      this.thoughtCount = nextThoughtCount;
    }
    const nextUnrecovered = dto.summary?.counts?.unrecovered_failure_count ?? 0;
    if (this.unrecoveredFailureCount !== nextUnrecovered) {
      this.unrecoveredFailureCount = nextUnrecovered;
      structureChanged = true;
    }
    const nextThoughtMs = dto.thought_duration_ms ?? 0;
    if (this.thoughtDurationMs !== nextThoughtMs) {
      this.thoughtDurationMs = nextThoughtMs;
      structureChanged = true;
    }
    const nextWorkMs = dto.work_duration_ms ?? 0;
    if (this.workDurationMs !== nextWorkMs) {
      this.workDurationMs = nextWorkMs;
      structureChanged = true;
    }
    const nextStartedMs = dto.started_at_ms ?? 0;
    if (this.startedAtMs !== nextStartedMs) {
      this.startedAtMs = nextStartedMs;
      structureChanged = true;
    }
    const nextLatestActMs = dto.latest_activity_ms ?? 0;
    if (this.latestActivityMs !== nextLatestActMs) {
      this.latestActivityMs = nextLatestActMs;
    }
    const nextLabel = dto.label ?? '';
    if (this.label !== nextLabel) {
      this.label = nextLabel;
      structureChanged = true;
    }
    const nextRunning = dto.has_running_step === true;
    if (this.isRunning !== nextRunning) {
      this.isRunning = nextRunning;
      structureChanged = true;
    }
    const nextFollowing = dto.has_following_content === true;
    if (this.hasFollowingContent !== nextFollowing) {
      this.hasFollowingContent = nextFollowing;
      structureChanged = true;
    }
    const nextWorkOrdinal = dto.work_ordinal ?? 0;
    if (this.workOrdinal !== nextWorkOrdinal) {
      this.workOrdinal = nextWorkOrdinal;
    }
    const nextFoldHint = dto.fold_hint ?? null;
    if (!foldHintsEqual(this.foldHint, nextFoldHint)) {
      this.foldHint = nextFoldHint;
      structureChanged = true;
    }

    if (dto.item !== undefined) {
      if (resolveItem !== undefined) {
        const resolved = resolveItem(dto.item);
        if (this.item !== resolved) {
          this.item = resolved;
          structureChanged = true;
        }
      } else {
        const incomingKey = deriveTimelineItemKey(dto.item);
        if (this.item !== null && this.item.itemKey === incomingKey) {
          if (this.item.patchFromDto(dto.item)) {
            structureChanged = true;
          }
        } else {
          this.item = new OrbitTimelineItemModel(dto.item);
          structureChanged = true;
        }
      }
    } else if (this.item !== null) {
      this.item = null;
      structureChanged = true;
    }

    const incomingItems = dto.items ?? [];
    if (incomingItems.length === 0) {
      if (this.items.length > 0) {
        this.items = EMPTY_TIMELINE_ITEMS;
        this.itemsVersion += 1;
        structureChanged = true;
      }
      if (this.itemByKey.size > 0) {
        this.itemByKey.clear();
      }
    } else if (resolveItem !== undefined) {
      const prevItems = this.items;
      const prevItemCount = prevItems.length;
      let listChanged = prevItemCount !== incomingItems.length;
      const resolvedItems: OrbitTimelineItemModel[] = [];
      for (let i = 0; i < incomingItems.length; i++) {
        const model = resolveItem(incomingItems[i]);
        resolvedItems.push(model);
        if (!listChanged && prevItems[i] !== model) {
          listChanged = true;
        }
      }
      if (listChanged) {
        this.items = resolvedItems;
        this.itemsVersion += 1;
        structureChanged = true;
      }
      if (this.itemByKey.size > 0) {
        this.itemByKey.clear();
      }
    } else {
      const prevItems = this.items;
      const prevItemCount = prevItems.length;
      let listChanged = prevItemCount !== incomingItems.length;
      let replacedOrRemoved = prevItemCount > incomingItems.length;
      const resolvedItems: OrbitTimelineItemModel[] = [];
      for (let i = 0; i < incomingItems.length; i++) {
        const itemDto = incomingItems[i];
        const key = deriveTimelineItemKey(itemDto);
        let model = this.itemByKey.get(key);
        if (model !== undefined) {
          if (model.patchFromDto(itemDto)) {
            structureChanged = true;
          }
        } else {
          model = new OrbitTimelineItemModel(itemDto);
          this.itemByKey.set(key, model);
          structureChanged = true;
        }
        resolvedItems.push(model);
        if (!listChanged && prevItems[i] !== model) {
          listChanged = true;
          replacedOrRemoved = true;
        }
      }
      if (listChanged) {
        this.items = resolvedItems;
        this.itemsVersion += 1;
        structureChanged = true;
      }
      if (this.itemByKey.size > incomingItems.length || replacedOrRemoved) {
        const nextKeys: Set<string> = new Set<string>();
        for (let i = 0; i < incomingItems.length; i++) {
          nextKeys.add(deriveTimelineItemKey(incomingItems[i]));
        }
        if (this.itemByKey.size > nextKeys.size) {
          const staleKeys: string[] = [];
          this.itemByKey.forEach((_val: OrbitTimelineItemModel, k: string): void => {
            if (!nextKeys.has(k)) {
              staleKeys.push(k);
            }
          });
          for (let i = 0; i < staleKeys.length; i++) {
            this.itemByKey.delete(staleKeys[i]);
          }
        }
      }
    }
    return structureChanged;
  }

  /**
   * Synchronizes per-item reactive `@Trace` flags directly onto each `OrbitTimelineItemModel`
   * so child components update immediately under stable `ForEach` keys (`item.itemKey`).
   */
  public syncStepItemFlags(
    isGroupActive: boolean,
    _turnLatestActivityMs: number,
    _turnLatestVisibleProgressMs: number
  ): void {
    const count = this.items.length;
    if (count === 0) {
      return;
    }
    let trailingFailureStart: number | null = null;
    if (this.foldHint !== null) {
      trailingFailureStart =
        this.foldHint.trailing_failure_start !== undefined
          ? this.foldHint.trailing_failure_start
          : null;
    } else {
      for (let i = 0; i < count; i++) {
        const it = this.items[i];
        if (it.itemType !== 'tool_call') {
          continue;
        }
        if (it.status === 'failed' || it.status === 'denied') {
          if (trailingFailureStart === null) {
            trailingFailureStart = i;
          }
        } else if (it.status === 'completed') {
          trailingFailureStart = null;
        }
      }
    }
    const lastIdx = count - 1;
    for (let i = 0; i < count; i++) {
      const it = this.items[i];
      const nextTrailing =
        !isGroupActive &&
        trailingFailureStart !== null &&
        i >= trailingFailureStart &&
        it.itemType === 'tool_call' &&
        (it.status === 'failed' || it.status === 'denied');
      if (it.isTrailingFailure !== nextTrailing) {
        it.isTrailingFailure = nextTrailing;
      }
      const nextThinking = isGroupActive && it.itemType === 'assistant_thinking' && i === lastIdx;
      if (it.isActiveThinking !== nextThinking) {
        it.isActiveThinking = nextThinking;
      }
    }
  }

  public reconcileAnchorChange(nextAnchorSeq: number): void {
    if (this.earlierStepsRevealed && this.earlierStepsAnchorSeq >= 0) {
      if (this.earlierStepsAnchorSeq === 0 && nextAnchorSeq > 0) {
        this.earlierStepsAnchorSeq = nextAnchorSeq;
      } else if (this.earlierStepsAnchorSeq !== nextAnchorSeq) {
        this.earlierStepsRevealed = false;
        this.earlierStepsAnchorSeq = -1;
      }
    }
  }
}

function workSummaryClausesEqual(
  a: WorkSummaryClauseDto[],
  b: WorkSummaryClauseDto[]
): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (
      a[i].kind !== b[i].kind ||
      a[i].count !== b[i].count ||
      (a[i].target ?? null) !== (b[i].target ?? null) ||
      (a[i].failed === true) !== (b[i].failed === true)
    ) {
      return false;
    }
  }
  return true;
}

function turnDiffsEqual(a: TurnFileDiffSummaryDto[], b: TurnFileDiffSummaryDto[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (
      a[i].path !== b[i].path ||
      a[i].additions !== b[i].additions ||
      a[i].deletions !== b[i].deletions
    ) {
      return false;
    }
  }
  return true;
}

@ObservedV2
export class OrbitStageTurnModel {
  // Mutable solely via `rekeyForBoundaryMerge` when a partial `turn-init-*` boundary turn absorbs
  // its prepended opener without discarding already-mounted item/block/row identities.
  turnKey: string;
  @Trace turnIndex: number = 0;
  @Trace anchorSeq: number = 0;
  @Trace workOrdinal: number = 0;
  @Trace isCompactionCommand: boolean = false;
  @Trace userPrompt: OrbitTimelineItemModel | null = null;
  @Trace agentMessage: OrbitTimelineItemModel | null = null;
  // Projection-only arrays kept non-`@Trace` (only `turnDiffs` is bound directly by `StageChangesBar`).
  foldedSteps: OrbitTimelineItemModel[] = [];
  liveSegments: OrbitLiveSegmentModel[] = [];
  displaySegments: OrbitLiveSegmentModel[] = [];
  @Trace terminalReply: OrbitTimelineItemModel | null = null;
  @Trace lastAssistantReply: OrbitTimelineItemModel | null = null;
  notices: OrbitTimelineItemModel[] = [];
  compactions: OrbitCompactionModel[] = [];
  @Trace turnDiffs: TurnFileDiffSummaryDto[] = [];
  @Trace workSummaryLabel: string = '';
  workSummaryClauses: WorkSummaryClauseDto[] = [];
  @Trace workSummaryLiveLabel: string = '';
  @Trace workSummaryLiveDetail: string = '';
  @Trace workSummaryIncludesFailure: boolean = false;
  @Trace thoughtDurationMs: number = 0;
  @Trace workDurationMs: number = 0;
  @Trace turnDurationMs: number = 0;
  @Trace hasError: boolean = false;
  @Trace hasUnrecoveredError: boolean = false;
  @Trace hasActiveItem: boolean = false;
  @Trace startedAtMs: number = 0;
  @Trace trailingActivityStartedAtMs: number = 0;
  @Trace completedAtMs: number = 0;
  @Trace latestActivityMs: number = 0;
  @Trace latestVisibleProgressMs: number = 0;
  @Trace foldHint: TurnFoldHintDto | null = null;
  @Trace stepsExpanded: boolean = false;
  @Trace userStepsExpandState: number = 0; // 0 = auto, 1 = user expanded, -1 = user collapsed
  @Trace earlierStepsRevealed: boolean = false;
  @Trace earlierStepsAnchorSeq: number = -1;
  @Trace changesExpanded: boolean = false;
  @Trace hasVisibleBody: boolean = false;
  hasVisibleBodyKnown: boolean = false;
  @Trace forkUpToSeq: number | null = null;
  @Trace footerReplyText: string = '';
  @Trace effectiveWorkDurationMs: number = 0;
  patchRevision: number = 0;
  /** Bumped only when turn structure/segments/block count/kind/`isPlainSingleSpan`/fold/step/stall/error changes (NOT pure in-place streaming text growth). */
  structureRevision: number = 0;
  /** Bumped when settled-only footer/changes-bar metadata (`footerReplyText`, `forkUpToSeq`, `turnDiffs`, `completedAtMs`, `anchorSeq`, item `seq`/`rawText`) changes. */
  settledMetaRevision: number = 0;
  /** Non-reactive turn index mirror updated during remote history prepends without re-building visible rows. */
  plainTurnIndex: number = 0;

  private lastSyncedActive: boolean | null = null;
  private lastSyncedPatchRev: number = -1;
  private turnItemPool: Map<string, OrbitTimelineItemModel> = new Map<string, OrbitTimelineItemModel>();
  private segmentByKey: Map<string, OrbitLiveSegmentModel> = new Map<string, OrbitLiveSegmentModel>();
  private displaySegmentByKey: Map<string, OrbitLiveSegmentModel> = new Map<string, OrbitLiveSegmentModel>();
  private compactionByKey: Map<string, OrbitCompactionModel> = new Map<string, OrbitCompactionModel>();

  constructor(dto?: StageTurnDto, syncFlags: boolean = true) {
    this.turnKey = dto !== undefined ? dto.key : '';
    if (dto !== undefined) {
      this.patchFromDto(dto, syncFlags);
    }
  }

  /**
   * Returns `true` iff `dto` shares at least one pooled timeline item with this turn model
   * (used to identify when a partial `turn-init-*` boundary turn absorbed its earlier opener
   * during older-history pagination and can be re-keyed in place with zero row/block churn).
   */
  public sharesTimelineItemWithDto(dto: StageTurnDto): boolean {
    if (this.turnItemPool.size === 0) {
      return false;
    }
    if (dto.terminal_reply !== null && this.turnItemPool.has(deriveTimelineItemKey(dto.terminal_reply))) {
      return true;
    }
    if (
      dto.last_assistant_reply !== undefined &&
      dto.last_assistant_reply !== null &&
      this.turnItemPool.has(deriveTimelineItemKey(dto.last_assistant_reply))
    ) {
      return true;
    }
    if (dto.user_prompt !== null && this.turnItemPool.has(deriveTimelineItemKey(dto.user_prompt))) {
      return true;
    }
    if (
      dto.agent_message !== undefined &&
      dto.agent_message !== null &&
      this.turnItemPool.has(deriveTimelineItemKey(dto.agent_message))
    ) {
      return true;
    }
    const segs = dto.display_segments !== undefined && dto.display_segments !== null
      ? dto.display_segments
      : dto.live_segments;
    for (let i = segs.length - 1; i >= 0; i--) {
      const seg = segs[i];
      if (seg.item !== undefined && this.turnItemPool.has(deriveTimelineItemKey(seg.item))) {
        return true;
      }
      if (seg.items !== undefined && seg.items.length > 0) {
        const lastItem = seg.items[seg.items.length - 1];
        if (this.turnItemPool.has(deriveTimelineItemKey(lastItem))) {
          return true;
        }
      }
    }
    return false;
  }

  public rekeyForBoundaryMerge(nextTurnKey: string): void {
    if (nextTurnKey.length > 0 && this.turnKey !== nextTurnKey) {
      this.turnKey = nextTurnKey;
    }
  }

  public patchFromDto(dto: StageTurnDto, syncFlags: boolean = true): void {
    let structureChanged = this.patchRevision === 0;
    let settledMetaChanged = this.patchRevision === 0;

    if (this.turnIndex !== dto.turn_index) {
      this.turnIndex = dto.turn_index;
    }
    this.plainTurnIndex = dto.turn_index;
    if (this.anchorSeq !== dto.anchor_seq) {
      this.anchorSeq = dto.anchor_seq;
      settledMetaChanged = true;
    }
    if (this.isCompactionCommand !== dto.is_compaction_command) {
      this.isCompactionCommand = dto.is_compaction_command;
      structureChanged = true;
      settledMetaChanged = true;
    }
    if (this.workSummaryLabel !== dto.work_summary_label) {
      this.workSummaryLabel = dto.work_summary_label;
      structureChanged = true;
    }
    const nextWorkClauses = dto.work_summary_clauses ?? [];
    if (!workSummaryClausesEqual(this.workSummaryClauses, nextWorkClauses)) {
      this.workSummaryClauses = nextWorkClauses;
      structureChanged = true;
    }
    if (this.workSummaryLiveLabel !== dto.work_summary_live_label) {
      this.workSummaryLiveLabel = dto.work_summary_live_label;
      structureChanged = true;
    }
    const nextLiveDetail = dto.work_summary_live_detail ?? '';
    if (this.workSummaryLiveDetail !== nextLiveDetail) {
      this.workSummaryLiveDetail = nextLiveDetail;
    }
    if (this.workSummaryIncludesFailure !== dto.work_summary_includes_failure) {
      this.workSummaryIncludesFailure = dto.work_summary_includes_failure;
      structureChanged = true;
    }
    const nextThoughtMs = dto.thought_duration_ms ?? 0;
    if (this.thoughtDurationMs !== nextThoughtMs) {
      this.thoughtDurationMs = nextThoughtMs;
      structureChanged = true;
    }
    const nextWorkMs = dto.work_duration_ms ?? 0;
    if (this.workDurationMs !== nextWorkMs) {
      this.workDurationMs = nextWorkMs;
      structureChanged = true;
    }
    const nextTurnMs = dto.turn_duration_ms ?? 0;
    if (this.turnDurationMs !== nextTurnMs) {
      this.turnDurationMs = nextTurnMs;
      structureChanged = true;
    }
    if (this.hasError !== dto.has_error) {
      this.hasError = dto.has_error;
      structureChanged = true;
    }
    if (this.hasUnrecoveredError !== dto.has_unrecovered_error) {
      this.hasUnrecoveredError = dto.has_unrecovered_error;
      structureChanged = true;
    }
    if (this.hasActiveItem !== dto.has_active_item) {
      this.hasActiveItem = dto.has_active_item;
    }
    const nextStarted = dto.started_at_ms ?? 0;
    if (this.startedAtMs !== nextStarted) {
      this.startedAtMs = nextStarted;
      structureChanged = true;
    }
    const nextTrailingStart = dto.trailing_activity_started_at_ms ?? 0;
    if (this.trailingActivityStartedAtMs !== nextTrailingStart) {
      this.trailingActivityStartedAtMs = nextTrailingStart;
      structureChanged = true;
    }
    const nextCompleted = dto.completed_at_ms ?? 0;
    if (this.completedAtMs !== nextCompleted) {
      this.completedAtMs = nextCompleted;
      structureChanged = true;
      settledMetaChanged = true;
    }
    const nextLatestAct = dto.latest_activity_ms ?? 0;
    const nextLatestVis = dto.latest_visible_progress_ms ?? 0;
    if (this.latestActivityMs !== nextLatestAct) {
      this.latestActivityMs = nextLatestAct;
    }
    if (this.latestVisibleProgressMs !== nextLatestVis) {
      this.latestVisibleProgressMs = nextLatestVis;
    }
    const nextFoldHint = dto.fold_hint ?? null;
    if (!foldHintsEqual(this.foldHint, nextFoldHint)) {
      this.foldHint = nextFoldHint;
      structureChanged = true;
    }
    // Preserve earlierStepsRevealed across optimistic anchorSeq (0 -> >0); reset on rewind/change.
    if (this.earlierStepsRevealed && this.earlierStepsAnchorSeq >= 0) {
      if (this.earlierStepsAnchorSeq === 0 && dto.anchor_seq > 0) {
        this.earlierStepsAnchorSeq = dto.anchor_seq;
      } else if (this.earlierStepsAnchorSeq !== dto.anchor_seq) {
        this.earlierStepsRevealed = false;
        this.earlierStepsAnchorSeq = -1;
      }
    }

    // Deduplicate TimelineItemModel construction/patching across user_prompt, terminal_reply,
    // last_assistant_reply, folded_steps, live_segments, display_segments, and notices using a
    // monotonic integer stamp (zero per-delta Set allocations on the 40Hz streaming hot path).
    const patchToken = nextTurnPatchToken;
    nextTurnPatchToken += 1;
    let liveUniqueCount = 0;
    const resolvePooledItem = (itemDto: TimelineItemDto): OrbitTimelineItemModel => {
      const key = deriveTimelineItemKey(itemDto);
      let model = this.turnItemPool.get(key);
      if (model !== undefined) {
        if (model.lastTurnPatchToken !== patchToken) {
          model.lastTurnPatchToken = patchToken;
          liveUniqueCount += 1;
          if (model.patchFromDto(itemDto)) {
            structureChanged = true;
          }
          if (model.lastPatchMetaChanged) {
            settledMetaChanged = true;
          }
        }
      } else {
        model = new OrbitTimelineItemModel(itemDto);
        model.lastTurnPatchToken = patchToken;
        this.turnItemPool.set(key, model);
        liveUniqueCount += 1;
        structureChanged = true;
        settledMetaChanged = true;
      }
      return model;
    };

    if (dto.user_prompt !== null) {
      const resolvedPrompt = resolvePooledItem(dto.user_prompt);
      if (this.userPrompt !== resolvedPrompt) {
        this.userPrompt = resolvedPrompt;
        structureChanged = true;
      }
    } else if (this.userPrompt !== null) {
      this.userPrompt = null;
      structureChanged = true;
    }

    if (dto.agent_message !== undefined && dto.agent_message !== null) {
      const resolvedAgentMsg = resolvePooledItem(dto.agent_message);
      if (this.agentMessage !== resolvedAgentMsg) {
        this.agentMessage = resolvedAgentMsg;
        structureChanged = true;
      }
    } else if (this.agentMessage !== null) {
      this.agentMessage = null;
      structureChanged = true;
    }

    if (dto.terminal_reply !== null) {
      const resolvedTerminal = resolvePooledItem(dto.terminal_reply);
      if (this.terminalReply !== resolvedTerminal) {
        this.terminalReply = resolvedTerminal;
        structureChanged = true;
      }
    } else if (this.terminalReply !== null) {
      this.terminalReply = null;
      structureChanged = true;
    }

    if (dto.last_assistant_reply !== undefined && dto.last_assistant_reply !== null) {
      const resolvedLastReply = resolvePooledItem(dto.last_assistant_reply);
      if (this.lastAssistantReply !== resolvedLastReply) {
        this.lastAssistantReply = resolvedLastReply;
        settledMetaChanged = true;
      }
    } else if (this.lastAssistantReply !== null) {
      this.lastAssistantReply = null;
      settledMetaChanged = true;
    }

    if (this.patchTimelineItemListPooled(this.foldedSteps, dto.folded_steps, resolvePooledItem)) {
      structureChanged = true;
    }
    const liveSegsStructChanged = this.patchSegmentList(
      this.liveSegments,
      this.segmentByKey,
      dto.live_segments,
      dto.anchor_seq,
      resolvePooledItem,
      this.displaySegmentByKey.size > 0 ? this.displaySegmentByKey : undefined
    );
    if (dto.display_segments !== undefined && dto.display_segments !== null) {
      if (
        this.patchSegmentList(
          this.displaySegments,
          this.displaySegmentByKey,
          dto.display_segments,
          dto.anchor_seq,
          resolvePooledItem,
          this.segmentByKey
        )
      ) {
        structureChanged = true;
      }
    } else {
      if (liveSegsStructChanged) {
        structureChanged = true;
      }
      // Reuse the exact `liveSegments` model instances in place so normal streaming deltas do NOT
      // allocate or patch a second identical set of segment/item/block models (P1-11).
      // Migrate any user fold state held in `displaySegmentByKey` back onto matching live models
      // before clearing (R3-08).
      if (this.displaySegmentByKey.size > 0) {
        this.displaySegmentByKey.forEach((dispModel: OrbitLiveSegmentModel, k: string): void => {
          const liveModel = this.segmentByKey.get(k);
          if (liveModel !== undefined && liveModel !== dispModel) {
            liveModel.stepsExpanded = dispModel.stepsExpanded;
            liveModel.userStepsExpandState = dispModel.userStepsExpandState;
            liveModel.earlierStepsRevealed = dispModel.earlierStepsRevealed;
            liveModel.earlierStepsAnchorSeq = dispModel.earlierStepsAnchorSeq;
          }
        });
        this.displaySegmentByKey.clear();
      }
      const prevDispCount = this.displaySegments.length;
      if (prevDispCount !== this.liveSegments.length) {
        structureChanged = true;
      }
      let addedDisp: OrbitLiveSegmentModel[] | null = null;
      for (let i = 0; i < this.liveSegments.length; i++) {
        const seg = this.liveSegments[i];
        if (i < prevDispCount) {
          if (this.displaySegments[i] !== seg) {
            this.displaySegments[i] = seg;
            structureChanged = true;
          }
        } else {
          if (addedDisp === null) {
            addedDisp = [];
          }
          addedDisp.push(seg);
        }
      }
      if (addedDisp !== null) {
        pushAllChunked<OrbitLiveSegmentModel>(this.displaySegments, addedDisp);
      } else if (prevDispCount > this.liveSegments.length) {
        this.displaySegments.splice(
          this.liveSegments.length,
          prevDispCount - this.liveSegments.length
        );
      }
    }
    if (dto.has_visible_body !== undefined) {
      if (!this.hasVisibleBodyKnown) {
        this.hasVisibleBodyKnown = true;
        settledMetaChanged = true;
      }
      if (this.hasVisibleBody !== dto.has_visible_body) {
        this.hasVisibleBody = dto.has_visible_body;
        settledMetaChanged = true;
      }
    } else if (this.hasVisibleBodyKnown) {
      this.hasVisibleBodyKnown = false;
      settledMetaChanged = true;
    }
    const nextForkSeq = dto.fork_up_to_seq !== undefined ? dto.fork_up_to_seq : null;
    if (this.forkUpToSeq !== nextForkSeq) {
      this.forkUpToSeq = nextForkSeq;
      settledMetaChanged = true;
    }
    const nextFooterReply = dto.footer_reply_text ?? '';
    if (this.footerReplyText !== nextFooterReply) {
      this.footerReplyText = nextFooterReply;
      settledMetaChanged = true;
    }
    const nextEffectiveWorkMs = dto.effective_work_duration_ms ?? 0;
    if (this.effectiveWorkDurationMs !== nextEffectiveWorkMs) {
      this.effectiveWorkDurationMs = nextEffectiveWorkMs;
      structureChanged = true;
    }
    if (this.patchTimelineItemListPooled(this.notices, dto.notices, resolvePooledItem)) {
      structureChanged = true;
    }
    if (this.patchCompactions(dto.compactions ?? [])) {
      structureChanged = true;
      settledMetaChanged = true;
    }

    if (this.turnItemPool.size > liveUniqueCount) {
      const stalePoolKeys: string[] = [];
      this.turnItemPool.forEach((val: OrbitTimelineItemModel, k: string): void => {
        if (val.lastTurnPatchToken !== patchToken) {
          stalePoolKeys.push(k);
        }
      });
      for (let i = 0; i < stalePoolKeys.length; i++) {
        this.turnItemPool.delete(stalePoolKeys[i]);
      }
    }

    if (!turnDiffsEqual(this.turnDiffs, dto.turn_diffs)) {
      this.turnDiffs = dto.turn_diffs;
      settledMetaChanged = true;
    }
    this.patchRevision += 1;
    if (structureChanged) {
      this.structureRevision += 1;
    }
    if (structureChanged || settledMetaChanged) {
      this.settledMetaRevision += 1;
    }
    if (syncFlags) {
      this.syncActiveTurnFlags(dto.has_active_item);
    }
  }

  public syncActiveTurnFlags(isTurnActive: boolean): void {
    if (
      this.lastSyncedActive === isTurnActive &&
      this.lastSyncedPatchRev === this.patchRevision
    ) {
      return;
    }
    this.lastSyncedActive = isTurnActive;
    this.lastSyncedPatchRev = this.patchRevision;
    const lastSegIdx = this.displaySegments.length - 1;
    for (let i = 0; i < this.displaySegments.length; i++) {
      const seg = this.displaySegments[i];
      if (seg.kind === 'step_group') {
        const isLastSeg = i === lastSegIdx;
        const isTrailingFailedGroup = !seg.isRunning && seg.unrecoveredFailureCount > 0;
        const isGroupActive =
          isTurnActive &&
          !seg.hasFollowingContent &&
          (seg.isRunning || (isLastSeg && !isTrailingFailedGroup));
        seg.syncStepItemFlags(
          isGroupActive,
          this.latestActivityMs,
          this.latestVisibleProgressMs
        );
      }
    }
    const foldedCount = this.foldedSteps.length;
    if (foldedCount > 0 && !isTurnActive) {
      const trailingStart =
        this.foldHint !== null && this.foldHint.trailing_failure_start !== undefined
          ? this.foldHint.trailing_failure_start
          : null;
      for (let i = 0; i < foldedCount; i++) {
        const it = this.foldedSteps[i];
        const nextTrailing =
          trailingStart !== null &&
          i >= trailingStart &&
          it.itemType === 'tool_call' &&
          (it.status === 'failed' || it.status === 'denied');
        if (it.isTrailingFailure !== nextTrailing) {
          it.isTrailingFailure = nextTrailing;
        }
        if (it.isActiveThinking) {
          it.isActiveThinking = false;
        }
      }
    }
  }

  private patchTimelineItemListPooled(
    target: OrbitTimelineItemModel[],
    incoming: TimelineItemDto[],
    resolveItem: (itemDto: TimelineItemDto) => OrbitTimelineItemModel
  ): boolean {
    const prevCount = target.length;
    if (incoming.length === 0) {
      if (prevCount > 0) {
        target.splice(0, prevCount);
        return true;
      }
      return false;
    }
    let changed = prevCount !== incoming.length;
    let added: OrbitTimelineItemModel[] | null = null;
    for (let i = 0; i < incoming.length; i++) {
      const model = resolveItem(incoming[i]);
      if (i < prevCount) {
        if (target[i] !== model) {
          target[i] = model;
          changed = true;
        }
      } else {
        if (added === null) {
          added = [];
        }
        added.push(model);
      }
    }
    if (added !== null) {
      pushAllChunked<OrbitTimelineItemModel>(target, added);
    } else if (prevCount > incoming.length) {
      target.splice(incoming.length, prevCount - incoming.length);
    }
    return changed;
  }

  private patchSegmentList(
    target: OrbitLiveSegmentModel[],
    indexMap: Map<string, OrbitLiveSegmentModel>,
    incoming: TurnLiveSegmentDto[],
    nextAnchorSeq: number,
    resolveItem: (itemDto: TimelineItemDto) => OrbitTimelineItemModel,
    fallbackStateSource?: Map<string, OrbitLiveSegmentModel>
  ): boolean {
    if (incoming.length === 0) {
      let changed = false;
      if (target.length > 0) {
        target.splice(0, target.length);
        changed = true;
      }
      if (indexMap.size > 0) {
        indexMap.clear();
      }
      if (target === this.displaySegments && this.workOrdinal !== 0) {
        this.workOrdinal = 0;
      }
      return changed;
    }
    const prevCount = target.length;
    let structureChanged = prevCount !== incoming.length;
    let replacedOrRemoved = prevCount > incoming.length;
    let added: OrbitLiveSegmentModel[] | null = null;
    let workGroupCount = 0;
    for (let i = 0; i < incoming.length; i++) {
      const segDto = incoming[i];
      if (segDto.kind === 'step_group') {
        workGroupCount += 1;
      }
      const key = segDto.key;
      let model = indexMap.get(key);
      if (model !== undefined) {
        if (model.patchFromDto(segDto, resolveItem)) {
          structureChanged = true;
        }
      } else {
        model = new OrbitLiveSegmentModel(segDto, resolveItem);
        structureChanged = true;
        // Preserve user-controlled fold/reveal state across `live_segments` <-> `display_segments`
        // transitions for the same stable segment key (e.g. when a hidden agent message arrives
        // mid-stream and creates the first `display_segments` rail, R3-08).
        if (fallbackStateSource !== undefined) {
          const prior = fallbackStateSource.get(key);
          if (prior !== undefined) {
            model.stepsExpanded = prior.stepsExpanded;
            model.userStepsExpandState = prior.userStepsExpandState;
            model.earlierStepsRevealed = prior.earlierStepsRevealed;
            model.earlierStepsAnchorSeq = prior.earlierStepsAnchorSeq;
          }
        }
        indexMap.set(key, model);
      }
      model.reconcileAnchorChange(nextAnchorSeq);
      if (i < prevCount) {
        if (target[i] !== model) {
          target[i] = model;
          replacedOrRemoved = true;
          structureChanged = true;
        }
      } else {
        if (added === null) {
          added = [];
        }
        added.push(model);
      }
    }
    if (added !== null) {
      pushAllChunked<OrbitLiveSegmentModel>(target, added);
    } else if (prevCount > incoming.length) {
      target.splice(incoming.length, prevCount - incoming.length);
    }
    if (indexMap.size > incoming.length || replacedOrRemoved) {
      const nextKeys: Set<string> = new Set<string>();
      for (let i = 0; i < incoming.length; i++) {
        nextKeys.add(incoming[i].key);
      }
      if (indexMap.size > nextKeys.size) {
        const staleKeys: string[] = [];
        indexMap.forEach((_v: OrbitLiveSegmentModel, k: string): void => {
          if (!nextKeys.has(k)) {
            staleKeys.push(k);
          }
        });
        for (let i = 0; i < staleKeys.length; i++) {
          indexMap.delete(staleKeys[i]);
        }
      }
    }
    if (target === this.displaySegments && this.workOrdinal !== workGroupCount) {
      this.workOrdinal = workGroupCount;
    }
    return structureChanged;
  }

  private patchCompactions(incoming: TurnCompactionItemDto[]): boolean {
    if (incoming.length === 0) {
      let changed = false;
      if (this.compactions.length > 0) {
        this.compactions.splice(0, this.compactions.length);
        changed = true;
      }
      if (this.compactionByKey.size > 0) {
        this.compactionByKey.clear();
      }
      return changed;
    }
    const prevCount = this.compactions.length;
    let changed = prevCount !== incoming.length;
    let replacedOrRemoved = prevCount > incoming.length;
    let added: OrbitCompactionModel[] | null = null;
    for (let i = 0; i < incoming.length; i++) {
      const compDto = incoming[i];
      const key = `compaction:${compDto.seq}`;
      let model = this.compactionByKey.get(key);
      if (model !== undefined) {
        if (model.patchFromDto(compDto)) {
          changed = true;
        }
      } else {
        model = new OrbitCompactionModel(compDto);
        this.compactionByKey.set(key, model);
        changed = true;
      }
      if (i < prevCount) {
        if (this.compactions[i] !== model) {
          this.compactions[i] = model;
          replacedOrRemoved = true;
          changed = true;
        }
      } else {
        if (added === null) {
          added = [];
        }
        added.push(model);
      }
    }
    if (added !== null) {
      pushAllChunked<OrbitCompactionModel>(this.compactions, added);
    } else if (prevCount > incoming.length) {
      this.compactions.splice(incoming.length, prevCount - incoming.length);
    }
    if (this.compactionByKey.size > incoming.length || replacedOrRemoved) {
      const nextKeys: Set<string> = new Set<string>();
      for (let i = 0; i < incoming.length; i++) {
        nextKeys.add(`compaction:${incoming[i].seq}`);
      }
      if (this.compactionByKey.size > nextKeys.size) {
        const staleKeys: string[] = [];
        this.compactionByKey.forEach((_v: OrbitCompactionModel, k: string): void => {
          if (!nextKeys.has(k)) {
            staleKeys.push(k);
          }
        });
        for (let i = 0; i < staleKeys.length; i++) {
          this.compactionByKey.delete(staleKeys[i]);
        }
      }
    }
    return changed;
  }
}
