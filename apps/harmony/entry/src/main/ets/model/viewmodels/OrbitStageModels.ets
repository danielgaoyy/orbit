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
  TurnLiveSegmentDto
} from '../OrbitTypes';

/** Unified hard stall threshold (ms) matching Rust `stage::STAGE_STALL_HARD_MS` and Desktop. */
export const STAGE_STALL_THRESHOLD_MS: number = 90_000;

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
  h = fnv1aSep(h);
  h = fnv1aUpdate(h, `${dto.ordered === true ? 1 : 0}:${dto.index ?? 0}:${dto.checked === true ? 1 : (dto.checked === false ? 0 : -1)}:${dto.depth ?? 0}`);
  h = fnv1aSep(h);
  const spans = dto.spans ?? [];
  h = fnv1aUpdate(h, `s${spans.length}`);
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    h = fnv1aSep(h);
    h = fnv1aUpdate(h, sp.text);
    h = fnv1aUpdate(
      h,
      `${sp.bold ? 1 : 0}${sp.italic ? 1 : 0}${sp.strikethrough ? 1 : 0}${sp.inline_code ? 1 : 0}${sp.math_complex === true ? 1 : 0}${sp.link_url ?? ''}${sp.math_unicode ?? ''}`
    );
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
          h = fnv1aSep(h);
          h = fnv1aUpdate(h, hd.spans[j].text);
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
            h = fnv1aSep(h);
            h = fnv1aUpdate(h, cellSpans[j].text);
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

let stageResourceResolver: ((res: Resource) => string) | null = null;

export function setStageResourceResolver(resolver: ((res: Resource) => string) | null): void {
  stageResourceResolver = resolver;
}

export function resolveInlineMathCapsulePiece(): string {
  const res = $r('app.string.math_block_label');
  if (stageResourceResolver !== null) {
    const resolved = stageResourceResolver(res).trim();
    if (resolved.length > 0) {
      return ` ${resolved} `;
    }
  }
  return ' Formula '; // i18n-ignore
}

function buildRenderedPlainTextWithMappings(
  dto: RichBlockDto,
  mathCapsulePiece: string
): RenderedPlainTextResult {
  const spans = dto.spans ?? [];
  const mappings: RenderedQuoteRangeMapping[] = [];
  if (spans.length === 0) {
    return {
      text: dto.raw_code ?? dto.tex ?? '',
      mappings: mappings
    };
  }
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
        const placeholder = mathCapsulePiece;
        out += placeholder;
        const trimmedTex = sp.text.trim();
        const sourceText = trimmedTex.startsWith('$') && trimmedTex.endsWith('$')
          ? trimmedTex
          : (trimmedTex.length > 0 ? `$${trimmedTex}$` : '');
        if (sourceText.length > 0) {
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
      out += ` ${sp.text} `;
    } else {
      out += sp.text;
    }
  }
  return {
    text: out,
    mappings: mappings
  };
}

/**
 * Resolves a user text-selection range `[start, end)` on `renderedPlainText` back to original
 * quotable source text, substituting any complex-formula capsule (`' 公式 '`) that intersects
 * the selection with its original LaTeX TeX source (P1-10).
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
          if (
            prevCell[j].text !== nextCell[j].text ||
            (prevCell[j].link_url ?? '') !== (nextCell[j].link_url ?? '') ||
            prevCell[j].inline_code !== nextCell[j].inline_code ||
            prevCell[j].bold !== nextCell[j].bold
          ) {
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

@ObservedV2
export class OrbitRichBlockModel {
  readonly blockKey: string;
  @Trace kind: string = '';
  @Trace level: number = 0;
  @Trace spans: OrbitInlineSpanModel[] = [];
  @Trace plainText: string = '';
  @Trace renderedPlainText: string = '';
  @Trace language: string = '';
  @Trace rawCode: string = '';
  @Trace rawCodeLines: string[] = [];
  @Trace codeLines: HighlightedLineDto[] = [];
  @Trace diagramKind: string = '';
  @Trace ordered: boolean = false;
  @Trace listIndex: number = 0;
  @Trace depth: number = 0;
  @Trace tableAlignments: string[] = [];
  @Trace tableHeaders: TableCellDto[] = [];
  @Trace tableRows: TableRowDto[] = [];
  @Trace tableHeaderTexts: string[] = [];
  @Trace tableRowTexts: string[][] = [];
  @Trace tableRowModels: OrbitTableRowModel[] = [];
  @Trace tableContentVersion: number = 0;
  @Trace renderedQuoteMappings: RenderedQuoteRangeMapping[] = [];
  @Trace mathTex: string = '';
  @Trace mathMl: string = '';
  @Trace mathUnicode: string = '';
  @Trace checked: boolean | null = null;
  @Trace isPlainSingleSpan: boolean = false;
  @Trace blockVersion: number = 0;
  contentSig: string = '';
  rawDto: RichBlockDto;

  constructor(blockKey: string, dto: RichBlockDto) {
    this.blockKey = blockKey;
    this.rawDto = dto;
    this.patchFromDto(dto);
  }

  public patchFromDto(dto: RichBlockDto): void {
    const nextSig = computeRichBlockContentSig(dto);
    if (nextSig === this.contentSig && this.contentSig.length > 0) {
      return;
    }
    this.contentSig = nextSig;
    this.rawDto = dto;

    if (this.kind !== dto.kind) {
      this.kind = dto.kind;
    }
    const nextLevel = dto.level ?? 0;
    if (this.level !== nextLevel) {
      this.level = nextLevel;
    }
    const nextLang = dto.language ?? '';
    if (this.language !== nextLang) {
      this.language = nextLang;
    }
    const incomingCodeLines = dto.lines ?? [];
    const nextCode = dto.raw_code ?? '';
    if (this.rawCode !== nextCode) {
      this.rawCode = nextCode;
      if (dto.kind === 'code_block' && incomingCodeLines.length === 0 && nextCode.length > 0) {
        this.rawCodeLines = nextCode.split('\n');
      } else if (this.rawCodeLines.length > 0) {
        this.rawCodeLines = [];
      }
    } else if (
      dto.kind === 'code_block' &&
      incomingCodeLines.length === 0 &&
      nextCode.length > 0 &&
      this.rawCodeLines.length === 0
    ) {
      this.rawCodeLines = nextCode.split('\n');
    }
    const nextDiagram = dto.diagram_kind ?? '';
    if (this.diagramKind !== nextDiagram) {
      this.diagramKind = nextDiagram;
    }
    if (incomingCodeLines.length > 0 || this.codeLines.length > 0) {
      this.codeLines = incomingCodeLines;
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
    if (dto.kind === 'table') {
      this.tableAlignments = dto.alignments ?? [];
      this.tableHeaders = normalizeTableHeaders(dto.headers);
      this.tableRows = normalizeTableRows(dto.rows);
      this.tableHeaderTexts = tableHeadersToStrings(this.tableHeaders);
      this.tableRowTexts = tableRowsToStrings(this.tableRows);
      let tableMutated = this.tableRowModels.length !== this.tableRowTexts.length;
      for (let r = 0; r < this.tableRowTexts.length; r++) {
        const rowCells = this.tableRowTexts[r];
        const rowCellSpans: InlineSpanDto[][] = [];
        if (r < this.tableRows.length) {
          const dtoCells = this.tableRows[r].cells;
          for (let c = 0; c < dtoCells.length; c++) {
            rowCellSpans.push(dtoCells[c].spans);
          }
        }
        if (r < this.tableRowModels.length) {
          if (this.tableRowModels[r].patchCells(rowCells, rowCellSpans)) {
            tableMutated = true;
          }
        } else {
          this.tableRowModels.push(new OrbitTableRowModel(`${this.blockKey}:tr_${r}`, rowCells, rowCellSpans));
          tableMutated = true;
        }
      }
      if (this.tableRowModels.length > this.tableRowTexts.length) {
        this.tableRowModels.splice(
          this.tableRowTexts.length,
          this.tableRowModels.length - this.tableRowTexts.length
        );
        tableMutated = true;
      }
      if (tableMutated || this.tableContentVersion === 0) {
        this.tableContentVersion += 1;
      }
    } else if (this.tableRowModels.length > 0 || this.tableHeaderTexts.length > 0) {
      this.tableAlignments = [];
      this.tableHeaders = [];
      this.tableRows = [];
      this.tableHeaderTexts = [];
      this.tableRowTexts = [];
      this.tableRowModels = [];
    }

    const incomingSpans = dto.spans ?? [];
    const nextPlain = incomingSpans.length > 0
      ? spansToPlainText(incomingSpans)
      : (dto.raw_code ?? dto.tex ?? '');
    if (this.plainText !== nextPlain) {
      this.plainText = nextPlain;
    }
    let nextIsPlainSingle = false;
    if (incomingSpans.length === 1) {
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
    }
    if (nextIsPlainSingle) {
      if (this.renderedPlainText !== nextPlain) {
        this.renderedPlainText = nextPlain;
      }
      if (this.renderedQuoteMappings.length > 0) {
        this.renderedQuoteMappings = [];
      }
      // Plain single-span blocks render strictly via `renderedPlainText` (`OrbitPlainQuotableText`);
      // avoid allocating unused `OrbitInlineSpanModel` objects.
      if (this.spans.length > 0) {
        this.spans.splice(0, this.spans.length);
      }
    } else {
      const mathCapsulePiece = resolveInlineMathCapsulePiece();
      const renderedRes = buildRenderedPlainTextWithMappings(dto, mathCapsulePiece);
      if (this.renderedPlainText !== renderedRes.text) {
        this.renderedPlainText = renderedRes.text;
      }
      this.renderedQuoteMappings = renderedRes.mappings;
      for (let i = 0; i < incomingSpans.length; i++) {
        const spDto = incomingSpans[i];
        if (i < this.spans.length) {
          this.spans[i].patchFromDto(spDto, mathCapsulePiece);
        } else {
          this.spans.push(
            new OrbitInlineSpanModel(`${this.blockKey}:sp#${i}`, spDto, mathCapsulePiece)
          );
        }
      }
      if (this.spans.length > incomingSpans.length) {
        this.spans.splice(incomingSpans.length, this.spans.length - incomingSpans.length);
      }
    }
    this.blockVersion += 1;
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

  public patchFromDto(dto: TurnCompactionItemDto): void {
    if (this.seq !== dto.seq) {
      this.seq = dto.seq;
    }
    if (this.label !== dto.label) {
      this.label = dto.label;
    }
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
  @Trace blocks: OrbitRichBlockModel[] = [];
  @Trace rawBlocks: RichBlockDto[] = [];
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
  @Trace showStallBanner: boolean = false;
  rawDto: TimelineItemDto;

  private blockByKey: Map<string, OrbitRichBlockModel> = new Map<string, OrbitRichBlockModel>();
  private blocksCompositeSig: string = '';

  constructor(dto: TimelineItemDto) {
    this.itemKey = deriveTimelineItemKey(dto);
    this.rawDto = dto;
    this.patchFromDto(dto);
  }

  public patchFromDto(dto: TimelineItemDto): void {
    this.rawDto = dto;

    if (this.itemType !== dto.item_type) {
      this.itemType = dto.item_type;
    }
    if (this.seq !== dto.seq) {
      this.seq = dto.seq;
    }
    const nextStatus = dto.status ?? '';
    if (this.status !== nextStatus) {
      this.status = nextStatus;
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
    if (this.permissionContext !== nextPermCtx) {
      this.permissionContext = nextPermCtx;
    }
    const nextGuardian = dto.guardian_assessment ?? null;
    if (this.guardianAssessment !== nextGuardian) {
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
      if (this.badges.length !== dto.badges.length || dto.badges.length > 0) {
        this.badges = dto.badges;
      }
    } else if (this.badges.length > 0) {
      this.badges = [];
    }
    if (dto.inferred_badges !== undefined) {
      if (this.inferredBadges.length !== dto.inferred_badges.length || dto.inferred_badges.length > 0) {
        this.inferredBadges = dto.inferred_badges;
      }
    } else if (this.inferredBadges.length > 0) {
      this.inferredBadges = [];
    }
    const nextDetail = dto.detail ?? null;
    if (this.detail !== nextDetail) {
      this.detail = nextDetail;
    }
    const nextDesc = dto.step_descriptor ?? null;
    if (this.stepDescriptor !== nextDesc) {
      this.stepDescriptor = nextDesc;
    }
    const nextDiffFiles = dto.diff_files ?? [];
    if (this.diffFiles.length !== nextDiffFiles.length || nextDiffFiles.length > 0) {
      this.diffFiles = nextDiffFiles;
    }
    const nextAllowed = dto.allowed_decisions ?? [];
    if (this.allowedDecisions.length !== nextAllowed.length || nextAllowed.length > 0) {
      this.allowedDecisions = nextAllowed;
    }
    const nextQuestions = dto.questions ?? [];
    if (this.questions.length !== nextQuestions.length || nextQuestions.length > 0) {
      this.questions = nextQuestions;
    }
    this.permissionDiffPreview = buildPermissionDiffPreviewFromDto(dto);

    this.patchBlocks(dto.blocks ?? []);
  }

  private patchBlocks(incoming: RichBlockDto[]): void {
    const nextKeys: Set<string> = new Set<string>();
    let sigParts = '';
    for (let i = 0; i < incoming.length; i++) {
      const blkDto = incoming[i];
      const key = deriveRichBlockKey(blkDto, i);
      nextKeys.add(key);
      let model = this.blockByKey.get(key);
      if (model !== undefined) {
        model.patchFromDto(blkDto);
      } else {
        model = new OrbitRichBlockModel(key, blkDto);
        this.blockByKey.set(key, model);
      }
      if (i < this.blocks.length) {
        if (this.blocks[i] !== model) {
          this.blocks[i] = model;
        }
      } else {
        this.blocks.push(model);
      }
      sigParts += `${model.contentSig}|`;
    }
    if (this.blocks.length > incoming.length) {
      this.blocks.splice(incoming.length, this.blocks.length - incoming.length);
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
    if (sigParts !== this.blocksCompositeSig) {
      this.blocksCompositeSig = sigParts;
      this.rawBlocks = incoming;
    }
  }
}

@ObservedV2
export class OrbitLiveSegmentModel {
  readonly segKey: string;
  @Trace kind: string = '';
  @Trace items: OrbitTimelineItemModel[] = [];
  @Trace item: OrbitTimelineItemModel | null = null;
  @Trace summary: string = '';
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
  ): void {
    if (this.kind !== dto.kind) {
      this.kind = dto.kind;
    }
    const nextSummary = dto.summary?.label ?? '';
    if (this.summary !== nextSummary) {
      this.summary = nextSummary;
    }
    const nextLiveSummary = dto.summary?.live_label ?? '';
    if (this.liveSummaryLabel !== nextLiveSummary) {
      this.liveSummaryLabel = nextLiveSummary;
    }
    const nextIncludesFailure = dto.summary?.label_includes_failure === true;
    if (this.summaryIncludesFailure !== nextIncludesFailure) {
      this.summaryIncludesFailure = nextIncludesFailure;
    }
    const nextActionSteps = dto.summary?.counts?.action_steps ?? 0;
    if (this.actionSteps !== nextActionSteps) {
      this.actionSteps = nextActionSteps;
    }
    const nextThoughtCount = dto.summary?.counts?.thought_count ?? 0;
    if (this.thoughtCount !== nextThoughtCount) {
      this.thoughtCount = nextThoughtCount;
    }
    const nextUnrecovered = dto.summary?.counts?.unrecovered_failure_count ?? 0;
    if (this.unrecoveredFailureCount !== nextUnrecovered) {
      this.unrecoveredFailureCount = nextUnrecovered;
    }
    const nextThoughtMs = dto.thought_duration_ms ?? 0;
    if (this.thoughtDurationMs !== nextThoughtMs) {
      this.thoughtDurationMs = nextThoughtMs;
    }
    const nextWorkMs = dto.work_duration_ms ?? 0;
    if (this.workDurationMs !== nextWorkMs) {
      this.workDurationMs = nextWorkMs;
    }
    const nextStartedMs = dto.started_at_ms ?? 0;
    if (this.startedAtMs !== nextStartedMs) {
      this.startedAtMs = nextStartedMs;
    }
    const nextLatestActMs = dto.latest_activity_ms ?? 0;
    if (this.latestActivityMs !== nextLatestActMs) {
      this.latestActivityMs = nextLatestActMs;
    }
    const nextLabel = dto.label ?? '';
    if (this.label !== nextLabel) {
      this.label = nextLabel;
    }
    const nextRunning = dto.has_running_step === true;
    if (this.isRunning !== nextRunning) {
      this.isRunning = nextRunning;
    }
    const nextFollowing = dto.has_following_content === true;
    if (this.hasFollowingContent !== nextFollowing) {
      this.hasFollowingContent = nextFollowing;
    }
    const nextWorkOrdinal = dto.work_ordinal ?? 0;
    if (this.workOrdinal !== nextWorkOrdinal) {
      this.workOrdinal = nextWorkOrdinal;
    }
    const nextFoldHint = dto.fold_hint ?? null;
    if (!foldHintsEqual(this.foldHint, nextFoldHint)) {
      this.foldHint = nextFoldHint;
    }

    if (dto.item !== undefined) {
      if (resolveItem !== undefined) {
        const resolved = resolveItem(dto.item);
        if (this.item !== resolved) {
          this.item = resolved;
        }
      } else {
        const incomingKey = deriveTimelineItemKey(dto.item);
        if (this.item !== null && this.item.itemKey === incomingKey) {
          this.item.patchFromDto(dto.item);
        } else {
          this.item = new OrbitTimelineItemModel(dto.item);
        }
      }
    } else if (this.item !== null) {
      this.item = null;
    }

    const incomingItems = dto.items ?? [];
    if (resolveItem !== undefined) {
      for (let i = 0; i < incomingItems.length; i++) {
        const model = resolveItem(incomingItems[i]);
        if (i < this.items.length) {
          if (this.items[i] !== model) {
            this.items[i] = model;
          }
        } else {
          this.items.push(model);
        }
      }
      if (this.items.length > incomingItems.length) {
        this.items.splice(incomingItems.length, this.items.length - incomingItems.length);
      }
      if (this.itemByKey.size > 0) {
        this.itemByKey.clear();
      }
    } else {
      const nextKeys: Set<string> = new Set<string>();
      for (let i = 0; i < incomingItems.length; i++) {
        const itemDto = incomingItems[i];
        const key = deriveTimelineItemKey(itemDto);
        nextKeys.add(key);
        let model = this.itemByKey.get(key);
        if (model !== undefined) {
          model.patchFromDto(itemDto);
        } else {
          model = new OrbitTimelineItemModel(itemDto);
          this.itemByKey.set(key, model);
        }
        if (i < this.items.length) {
          if (this.items[i] !== model) {
            this.items[i] = model;
          }
        } else {
          this.items.push(model);
        }
      }
      if (this.items.length > incomingItems.length) {
        this.items.splice(incomingItems.length, this.items.length - incomingItems.length);
      }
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

  /**
   * Synchronizes per-item reactive `@Trace` flags directly onto each `OrbitTimelineItemModel`
   * so child components update immediately under stable `ForEach` keys (`item.itemKey`).
   */
  public syncStepItemFlags(
    isGroupActive: boolean,
    turnLatestActivityMs: number,
    turnLatestVisibleProgressMs: number
  ): void {
    const count = this.items.length;
    if (count === 0) {
      return;
    }
    const latestAct = this.latestActivityMs > 0 ? this.latestActivityMs : turnLatestActivityMs;
    const stalled =
      isGroupActive &&
      latestAct > 0 &&
      turnLatestVisibleProgressMs > 0 &&
      (latestAct - turnLatestVisibleProgressMs) >= STAGE_STALL_THRESHOLD_MS;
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
      const isRunningTool =
        it.itemType === 'tool_call' &&
        (it.status === 'running' || (it.stepDescriptor !== null && it.stepDescriptor.is_running));
      const nextStall = stalled && isRunningTool && i === lastIdx;
      if (it.showStallBanner !== nextStall) {
        it.showStallBanner = nextStall;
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
  readonly turnKey: string;
  @Trace turnIndex: number = 0;
  @Trace anchorSeq: number = 0;
  @Trace workOrdinal: number = 0;
  @Trace isCompactionCommand: boolean = false;
  @Trace userPrompt: OrbitTimelineItemModel | null = null;
  @Trace agentMessage: OrbitTimelineItemModel | null = null;
  @Trace foldedSteps: OrbitTimelineItemModel[] = [];
  @Trace liveSegments: OrbitLiveSegmentModel[] = [];
  @Trace displaySegments: OrbitLiveSegmentModel[] = [];
  @Trace terminalReply: OrbitTimelineItemModel | null = null;
  @Trace lastAssistantReply: OrbitTimelineItemModel | null = null;
  @Trace notices: OrbitTimelineItemModel[] = [];
  @Trace compactions: OrbitCompactionModel[] = [];
  @Trace turnDiffs: TurnFileDiffSummaryDto[] = [];
  @Trace workSummaryLabel: string = '';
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
  /** Non-reactive turn index mirror updated during remote history prepends without re-building visible rows. */
  plainTurnIndex: number = 0;

  private lastSyncedActive: boolean | null = null;
  private lastSyncedPatchRev: number = -1;
  private turnItemPool: Map<string, OrbitTimelineItemModel> = new Map<string, OrbitTimelineItemModel>();
  private segmentByKey: Map<string, OrbitLiveSegmentModel> = new Map<string, OrbitLiveSegmentModel>();
  private displaySegmentByKey: Map<string, OrbitLiveSegmentModel> = new Map<string, OrbitLiveSegmentModel>();
  private compactionByKey: Map<string, OrbitCompactionModel> = new Map<string, OrbitCompactionModel>();

  constructor(dto?: StageTurnDto) {
    this.turnKey = dto !== undefined ? dto.key : '';
    if (dto !== undefined) {
      this.patchFromDto(dto);
    }
  }

  public patchFromDto(dto: StageTurnDto): void {
    if (this.turnIndex !== dto.turn_index) {
      this.turnIndex = dto.turn_index;
    }
    this.plainTurnIndex = dto.turn_index;
    if (this.anchorSeq !== dto.anchor_seq) {
      this.anchorSeq = dto.anchor_seq;
    }
    if (this.isCompactionCommand !== dto.is_compaction_command) {
      this.isCompactionCommand = dto.is_compaction_command;
    }
    if (this.workSummaryLabel !== dto.work_summary_label) {
      this.workSummaryLabel = dto.work_summary_label;
    }
    if (this.workSummaryLiveLabel !== dto.work_summary_live_label) {
      this.workSummaryLiveLabel = dto.work_summary_live_label;
    }
    const nextLiveDetail = dto.work_summary_live_detail ?? '';
    if (this.workSummaryLiveDetail !== nextLiveDetail) {
      this.workSummaryLiveDetail = nextLiveDetail;
    }
    if (this.workSummaryIncludesFailure !== dto.work_summary_includes_failure) {
      this.workSummaryIncludesFailure = dto.work_summary_includes_failure;
    }
    const nextThoughtMs = dto.thought_duration_ms ?? 0;
    if (this.thoughtDurationMs !== nextThoughtMs) {
      this.thoughtDurationMs = nextThoughtMs;
    }
    const nextWorkMs = dto.work_duration_ms ?? 0;
    if (this.workDurationMs !== nextWorkMs) {
      this.workDurationMs = nextWorkMs;
    }
    const nextTurnMs = dto.turn_duration_ms ?? 0;
    if (this.turnDurationMs !== nextTurnMs) {
      this.turnDurationMs = nextTurnMs;
    }
    if (this.hasError !== dto.has_error) {
      this.hasError = dto.has_error;
    }
    if (this.hasUnrecoveredError !== dto.has_unrecovered_error) {
      this.hasUnrecoveredError = dto.has_unrecovered_error;
    }
    if (this.hasActiveItem !== dto.has_active_item) {
      this.hasActiveItem = dto.has_active_item;
    }
    const nextStarted = dto.started_at_ms ?? 0;
    if (this.startedAtMs !== nextStarted) {
      this.startedAtMs = nextStarted;
    }
    const nextCompleted = dto.completed_at_ms ?? 0;
    if (this.completedAtMs !== nextCompleted) {
      this.completedAtMs = nextCompleted;
    }
    const nextLatestAct = dto.latest_activity_ms ?? 0;
    if (this.latestActivityMs !== nextLatestAct) {
      this.latestActivityMs = nextLatestAct;
    }
    const nextLatestVis = dto.latest_visible_progress_ms ?? 0;
    if (this.latestVisibleProgressMs !== nextLatestVis) {
      this.latestVisibleProgressMs = nextLatestVis;
    }
    const nextFoldHint = dto.fold_hint ?? null;
    const prevFoldHint = this.foldHint;
    if (
      prevFoldHint === null && nextFoldHint !== null ||
      prevFoldHint !== null && nextFoldHint === null ||
      (prevFoldHint !== null && nextFoldHint !== null && (
        prevFoldHint.threshold !== nextFoldHint.threshold ||
        prevFoldHint.recent_visible !== nextFoldHint.recent_visible ||
        prevFoldHint.hidden_count !== nextFoldHint.hidden_count ||
        prevFoldHint.is_worked_only_foldable !== nextFoldHint.is_worked_only_foldable ||
        prevFoldHint.trailing_failure_start !== nextFoldHint.trailing_failure_start
      ))
    ) {
      this.foldHint = nextFoldHint;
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
    // last_assistant_reply, folded_steps, live_segments, display_segments, and notices (cuts
    // per-turn allocations and rich-block hashing by 60–75%).
    const patchedItemKeys: Set<string> = new Set<string>();
    const liveItemKeys: Set<string> = new Set<string>();
    const resolvePooledItem = (itemDto: TimelineItemDto): OrbitTimelineItemModel => {
      const key = deriveTimelineItemKey(itemDto);
      liveItemKeys.add(key);
      let model = this.turnItemPool.get(key);
      if (model !== undefined) {
        if (!patchedItemKeys.has(key)) {
          model.patchFromDto(itemDto);
          patchedItemKeys.add(key);
        }
      } else {
        model = new OrbitTimelineItemModel(itemDto);
        this.turnItemPool.set(key, model);
        patchedItemKeys.add(key);
      }
      return model;
    };

    if (dto.user_prompt !== null) {
      const resolvedPrompt = resolvePooledItem(dto.user_prompt);
      if (this.userPrompt !== resolvedPrompt) {
        this.userPrompt = resolvedPrompt;
      }
    } else if (this.userPrompt !== null) {
      this.userPrompt = null;
    }

    if (dto.agent_message !== undefined && dto.agent_message !== null) {
      const resolvedAgentMsg = resolvePooledItem(dto.agent_message);
      if (this.agentMessage !== resolvedAgentMsg) {
        this.agentMessage = resolvedAgentMsg;
      }
    } else if (this.agentMessage !== null) {
      this.agentMessage = null;
    }

    if (dto.terminal_reply !== null) {
      const resolvedTerminal = resolvePooledItem(dto.terminal_reply);
      if (this.terminalReply !== resolvedTerminal) {
        this.terminalReply = resolvedTerminal;
      }
    } else if (this.terminalReply !== null) {
      this.terminalReply = null;
    }

    if (dto.last_assistant_reply !== undefined && dto.last_assistant_reply !== null) {
      const resolvedLastReply = resolvePooledItem(dto.last_assistant_reply);
      if (this.lastAssistantReply !== resolvedLastReply) {
        this.lastAssistantReply = resolvedLastReply;
      }
    } else if (this.lastAssistantReply !== null) {
      this.lastAssistantReply = null;
    }

    this.patchTimelineItemListPooled(this.foldedSteps, dto.folded_steps, resolvePooledItem);
    this.patchSegmentList(
      this.liveSegments,
      this.segmentByKey,
      dto.live_segments,
      dto.anchor_seq,
      resolvePooledItem,
      this.displaySegmentByKey.size > 0 ? this.displaySegmentByKey : undefined
    );
    if (dto.display_segments !== undefined && dto.display_segments !== null) {
      this.patchSegmentList(
        this.displaySegments,
        this.displaySegmentByKey,
        dto.display_segments,
        dto.anchor_seq,
        resolvePooledItem,
        this.segmentByKey
      );
    } else {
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
      for (let i = 0; i < this.liveSegments.length; i++) {
        const seg = this.liveSegments[i];
        if (i < this.displaySegments.length) {
          if (this.displaySegments[i] !== seg) {
            this.displaySegments[i] = seg;
          }
        } else {
          this.displaySegments.push(seg);
        }
      }
      if (this.displaySegments.length > this.liveSegments.length) {
        this.displaySegments.splice(
          this.liveSegments.length,
          this.displaySegments.length - this.liveSegments.length
        );
      }
    }
    if (dto.has_visible_body !== undefined) {
      this.hasVisibleBodyKnown = true;
      if (this.hasVisibleBody !== dto.has_visible_body) {
        this.hasVisibleBody = dto.has_visible_body;
      }
    } else {
      this.hasVisibleBodyKnown = false;
    }
    const nextForkSeq = dto.fork_up_to_seq !== undefined ? dto.fork_up_to_seq : null;
    if (this.forkUpToSeq !== nextForkSeq) {
      this.forkUpToSeq = nextForkSeq;
    }
    const nextFooterReply = dto.footer_reply_text ?? '';
    if (this.footerReplyText !== nextFooterReply) {
      this.footerReplyText = nextFooterReply;
    }
    const nextEffectiveWorkMs = dto.effective_work_duration_ms ?? 0;
    if (this.effectiveWorkDurationMs !== nextEffectiveWorkMs) {
      this.effectiveWorkDurationMs = nextEffectiveWorkMs;
    }
    this.patchTimelineItemListPooled(this.notices, dto.notices, resolvePooledItem);
    this.patchCompactions(dto.compactions ?? []);

    if (this.turnItemPool.size > liveItemKeys.size) {
      const stalePoolKeys: string[] = [];
      this.turnItemPool.forEach((_val: OrbitTimelineItemModel, k: string): void => {
        if (!liveItemKeys.has(k)) {
          stalePoolKeys.push(k);
        }
      });
      for (let i = 0; i < stalePoolKeys.length; i++) {
        this.turnItemPool.delete(stalePoolKeys[i]);
      }
    }

    if (!turnDiffsEqual(this.turnDiffs, dto.turn_diffs)) {
      this.turnDiffs = dto.turn_diffs;
    }
    this.patchRevision += 1;
    this.syncActiveTurnFlags(dto.has_active_item);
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
        if (it.showStallBanner) {
          it.showStallBanner = false;
        }
      }
    }
  }

  private patchTimelineItemListPooled(
    target: OrbitTimelineItemModel[],
    incoming: TimelineItemDto[],
    resolveItem: (itemDto: TimelineItemDto) => OrbitTimelineItemModel
  ): void {
    for (let i = 0; i < incoming.length; i++) {
      const model = resolveItem(incoming[i]);
      if (i < target.length) {
        if (target[i] !== model) {
          target[i] = model;
        }
      } else {
        target.push(model);
      }
    }
    if (target.length > incoming.length) {
      target.splice(incoming.length, target.length - incoming.length);
    }
  }

  private patchSegmentList(
    target: OrbitLiveSegmentModel[],
    indexMap: Map<string, OrbitLiveSegmentModel>,
    incoming: TurnLiveSegmentDto[],
    nextAnchorSeq: number,
    resolveItem: (itemDto: TimelineItemDto) => OrbitTimelineItemModel,
    fallbackStateSource?: Map<string, OrbitLiveSegmentModel>
  ): void {
    const nextKeys: Set<string> = new Set<string>();
    let workGroupCount = 0;
    for (let i = 0; i < incoming.length; i++) {
      const segDto = incoming[i];
      if (segDto.kind === 'step_group') {
        workGroupCount += 1;
      }
      const key = segDto.key;
      nextKeys.add(key);
      let model = indexMap.get(key);
      if (model !== undefined) {
        model.patchFromDto(segDto, resolveItem);
      } else {
        model = new OrbitLiveSegmentModel(segDto, resolveItem);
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
      if (i < target.length) {
        if (target[i] !== model) {
          target[i] = model;
        }
      } else {
        target.push(model);
      }
    }
    if (target.length > incoming.length) {
      target.splice(incoming.length, target.length - incoming.length);
    }
    const staleKeys: string[] = [];
    indexMap.forEach((_v: OrbitLiveSegmentModel, k: string): void => {
      if (!nextKeys.has(k)) {
        staleKeys.push(k);
      }
    });
    for (let i = 0; i < staleKeys.length; i++) {
      indexMap.delete(staleKeys[i]);
    }
    if (target === this.displaySegments && this.workOrdinal !== workGroupCount) {
      this.workOrdinal = workGroupCount;
    }
  }

  private patchCompactions(incoming: TurnCompactionItemDto[]): void {
    const nextKeys: Set<string> = new Set<string>();
    for (let i = 0; i < incoming.length; i++) {
      const compDto = incoming[i];
      const key = `compaction:${compDto.seq}`;
      nextKeys.add(key);
      let model = this.compactionByKey.get(key);
      if (model !== undefined) {
        model.patchFromDto(compDto);
      } else {
        model = new OrbitCompactionModel(compDto);
        this.compactionByKey.set(key, model);
      }
      if (i < this.compactions.length) {
        if (this.compactions[i] !== model) {
          this.compactions[i] = model;
        }
      } else {
        this.compactions.push(model);
      }
    }
    if (this.compactions.length > incoming.length) {
      this.compactions.splice(incoming.length, this.compactions.length - incoming.length);
    }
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
