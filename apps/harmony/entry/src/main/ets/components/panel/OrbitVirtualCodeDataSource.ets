import { HighlightedLineDto, HighlightedTokenDto } from '../../model/OrbitTypes';

export const ORBIT_CODE_HIGHLIGHT_PAGE_LINES: number = 160;
const MAX_DISPLAY_LINE_CHARS: number = 2048;
const MAX_HIGHLIGHT_LINE_CHARS: number = 4096;
const MAX_MEASURED_LINE_CHARS: number = 480;
const MAX_HIGHLIGHTED_PAGES_LRU: number = 20;

export interface SplitCodeMetrics {
  lines: string[];
  maxLineChars: number;
  lastLineStartOffset: number;
}

function charDisplayColumnWidth(code: number): number {
  if (code < 0x1100) {
    if (code === 13) {
      return 0;
    }
    return code === 9 ? 4 : 1;
  }
  if (code >= 0xD800 && code <= 0xDBFF) {
    return 2;
  }
  if (code >= 0xDC00 && code <= 0xDFFF) {
    return 0;
  }
  if (
    (code >= 0x1100 && code <= 0x115F) ||
    (code >= 0x2E80 && code <= 0xA4CF) ||
    (code >= 0xAC00 && code <= 0xD7A3) ||
    (code >= 0xF900 && code <= 0xFAFF) ||
    (code >= 0xFE10 && code <= 0xFE6F) ||
    (code >= 0xFF00 && code <= 0xFF60) ||
    (code >= 0xFFE0 && code <= 0xFFE6)
  ) {
    return 2;
  }
  return 1;
}

/**
 * Estimates monospace display column count for a code/diff line segment, weighting wide CJK,
 * fullwidth, emoji surrogate pairs (2 cols), and tabs (4 cols), clamped to `maxCols`.
 */
export function measureCodeLineDisplayColumns(
  raw: string,
  start: number = 0,
  end: number = raw.length,
  maxCols: number = MAX_MEASURED_LINE_CHARS
): number {
  let cols = 0;
  const safeEnd = Math.min(raw.length, end);
  for (let i = Math.max(0, start); i < safeEnd; i++) {
    cols += charDisplayColumnWidth(raw.charCodeAt(i));
    if (cols >= maxCols) {
      return maxCols;
    }
  }
  return cols;
}

/**
 * Safely clips a UTF-16 string at `maxChars` without splitting a surrogate pair.
 */
export function clipSafeUtf16(raw: string, maxChars: number): string {
  if (raw.length <= maxChars) {
    return raw;
  }
  let end = maxChars;
  if (end > 0) {
    const code = raw.charCodeAt(end - 1);
    if (code >= 0xD800 && code <= 0xDBFF) {
      end -= 1;
    }
  }
  return raw.substring(0, end);
}

/**
 * Single-pass O(N) line splitter that tracks max line width (clamped for layout stability)
 * and the start char offset of the final line so >2 MiB chunk appends can stitch split lines
 * without re-splitting the entire file.
 */
export function splitCodeContentToLines(content: string): SplitCodeMetrics {
  if (content.length === 0) {
    return { lines: [], maxLineChars: 40, lastLineStartOffset: 0 };
  }
  const lines: string[] = [];
  let maxChars = 40;
  let lineStart = 0;
  let lineCols = 0;
  let lastLineStartOffset = 0;
  const len = content.length;
  for (let i = 0; i < len; i++) {
    const code = content.charCodeAt(i);
    if (code === 10) {
      const lineEnd = (i > lineStart && content.charCodeAt(i - 1) === 13) ? i - 1 : i;
      if (lineCols > maxChars) {
        maxChars = Math.min(MAX_MEASURED_LINE_CHARS, lineCols);
      }
      lines.push(content.substring(lineStart, lineEnd));
      lastLineStartOffset = lineStart;
      lineStart = i + 1;
      lineCols = 0;
    } else if (lineCols < MAX_MEASURED_LINE_CHARS) {
      lineCols += charDisplayColumnWidth(code);
    }
  }
  if (lineStart < len) {
    if (lineCols > maxChars) {
      maxChars = Math.min(MAX_MEASURED_LINE_CHARS, lineCols);
    }
    lines.push(content.substring(lineStart, len));
    lastLineStartOffset = lineStart;
  }
  return {
    lines: lines,
    maxLineChars: maxChars,
    lastLineStartOffset: lastLineStartOffset
  };
}

function buildPlainTokens(rawText: string): HighlightedTokenDto[] {
  const display = rawText.length > MAX_DISPLAY_LINE_CHARS
    ? `${clipSafeUtf16(rawText, MAX_DISPLAY_LINE_CHARS)}…`
    : rawText;
  return [
    {
      text: display,
      fg_hex: '',
      light_fg_hex: '',
      bold: false,
      italic: false
    }
  ];
}

/**
 * Lightweight `@ObservedV2` line model handed out lazily by `OrbitVirtualCodeDataSource`.
 * Keeping `rowKey` immutable while mutating `@Trace tokens` lets on-demand syntax highlighting
 * upgrade visible lines in-place with zero `ListItem` teardown or scroll jump.
 */
@ObservedV2
export class OrbitCodeLineItem {
  public readonly rowKey: string;
  public readonly lineNumber: number;
  @Trace public tokens: HighlightedTokenDto[] = [];
  @Trace public highlighted: boolean = false;

  constructor(rowKey: string, lineNumber: number, tokens: HighlightedTokenDto[], highlighted: boolean) {
    this.rowKey = rowKey;
    this.lineNumber = lineNumber;
    this.tokens = tokens;
    this.highlighted = highlighted;
  }
}

/**
 * Virtualized `IDataSource` for mobile file preview:
 * - Exposes ALL lines immediately (`totalCount() === rawLines.length`) with zero "Load Full" button.
 * - Allocates `OrbitCodeLineItem` lazily only for the active viewport window (`pruneDistantItemCache`).
 * - Applies on-demand page syntax highlighting in-place via `@Trace` without resetting scroll offset.
 * - Supports seamless tail chunk appends for >2 MiB files via `DataOperationType.ADD`.
 */
export class OrbitVirtualCodeDataSource implements IDataSource {
  private fileSig: string = '';
  private rawLines: string[] = [];
  private maxLineCharsValue: number = 40;
  private lastLineStartOffsetValue: number = 0;
  private highlightPageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES;
  private highlightedByIndex: Map<number, HighlightedTokenDto[]> = new Map<number, HighlightedTokenDto[]>();
  private highlightedPages: Set<number> = new Set<number>();
  private itemCache: Map<number, OrbitCodeLineItem> = new Map<number, OrbitCodeLineItem>();
  private readonly listeners: DataChangeListener[] = [];

  public totalCount(): number {
    return this.rawLines.length;
  }

  public get maxLineChars(): number {
    return this.maxLineCharsValue;
  }

  public getData(index: number): OrbitCodeLineItem {
    if (index < 0 || index >= this.rawLines.length) {
      return new OrbitCodeLineItem(`${this.fileSig}_oob_${index}`, index + 1, [], false);
    }
    const existing = this.itemCache.get(index);
    if (existing !== undefined) {
      return existing;
    }
    const hlTokens = this.highlightedByIndex.get(index);
    const item = new OrbitCodeLineItem(
      `${this.fileSig}_${index + 1}`,
      index + 1,
      hlTokens !== undefined ? hlTokens : buildPlainTokens(this.rawLines[index]),
      hlTokens !== undefined
    );
    this.itemCache.set(index, item);
    return item;
  }

  public registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  public unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  public clear(): void {
    this.fileSig = '';
    this.rawLines = [];
    this.maxLineCharsValue = 40;
    this.lastLineStartOffsetValue = 0;
    this.highlightPageSize = ORBIT_CODE_HIGHLIGHT_PAGE_LINES;
    this.highlightedByIndex.clear();
    this.highlightedPages.clear();
    this.itemCache.clear();
    this.notifyReload();
  }

  /**
   * Initializes the full line index from `content` and seeds any initial highlighted lines
   * already computed by the host/daemon.
   */
  public reset(
    fileSig: string,
    content: string,
    initialHighlighted: HighlightedLineDto[],
    pageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES
  ): number {
    const split = splitCodeContentToLines(content);
    this.fileSig = fileSig;
    this.rawLines = split.lines;
    this.maxLineCharsValue = split.maxLineChars;
    this.lastLineStartOffsetValue = split.lastLineStartOffset;
    this.highlightPageSize = pageSize > 0 ? pageSize : ORBIT_CODE_HIGHLIGHT_PAGE_LINES;
    this.highlightedByIndex.clear();
    this.highlightedPages.clear();
    this.itemCache.clear();

    if (initialHighlighted.length > 0 && this.rawLines.length > 0) {
      const coveredCountsByPage: Map<number, number> = new Map<number, number>();
      for (let i = 0; i < initialHighlighted.length; i++) {
        const hl = initialHighlighted[i];
        const idx0 = hl.line_number - 1;
        if (idx0 >= 0 && idx0 < this.rawLines.length) {
          this.highlightedByIndex.set(idx0, hl.tokens);
          const pageIdx = Math.floor(idx0 / this.highlightPageSize);
          coveredCountsByPage.set(pageIdx, (coveredCountsByPage.get(pageIdx) ?? 0) + 1);
        }
      }
      coveredCountsByPage.forEach((count: number, pageIdx: number) => {
        const expected = Math.min(
          this.highlightPageSize,
          this.rawLines.length - pageIdx * this.highlightPageSize
        );
        if (expected > 0 && count >= expected) {
          this.highlightedPages.add(pageIdx);
        }
      });
    }

    this.notifyReload();
    return this.rawLines.length;
  }

  /**
   * Seamlessly stitches newly fetched tail content from a >2 MiB chunk merge onto the existing
   * line index, updating a mid-line split in place and emitting `DataOperationType.ADD` for new
   * lines so scroll position stays completely stable.
   */
  public appendMergedContent(mergedContent: string): number {
    if (this.rawLines.length === 0) {
      return this.reset(this.fileSig, mergedContent, []);
    }
    const prevCount = this.rawLines.length;
    const prevEndIdx = this.lastLineStartOffsetValue + this.rawLines[prevCount - 1].length;
    const prevEndedWithNewline =
      (prevEndIdx < mergedContent.length && mergedContent.charCodeAt(prevEndIdx) === 10) ||
      (prevEndIdx + 1 < mergedContent.length &&
        mergedContent.charCodeAt(prevEndIdx) === 13 &&
        mergedContent.charCodeAt(prevEndIdx + 1) === 10);

    // Re-split strictly from the start of the previous final line (O(newChunk), never O(fullFile)).
    const tailSlice = mergedContent.substring(this.lastLineStartOffsetValue);
    const tailSplit = splitCodeContentToLines(tailSlice);
    if (tailSplit.lines.length === 0) {
      return this.rawLines.length;
    }

    if (tailSplit.maxLineChars > this.maxLineCharsValue) {
      this.maxLineCharsValue = tailSplit.maxLineChars;
    }

    const firstNewLine = tailSplit.lines[0];
    const pageSize = this.highlightPageSize > 0 ? this.highlightPageSize : ORBIT_CODE_HIGHLIGHT_PAGE_LINES;
    const lastPage = Math.floor((prevCount - 1) / pageSize);
    if (!prevEndedWithNewline && firstNewLine !== this.rawLines[prevCount - 1]) {
      this.rawLines[prevCount - 1] = firstNewLine;
      this.highlightedPages.delete(lastPage);
      this.highlightedByIndex.delete(prevCount - 1);
      const cachedLast = this.itemCache.get(prevCount - 1);
      if (cachedLast !== undefined) {
        cachedLast.tokens = buildPlainTokens(firstNewLine);
        cachedLast.highlighted = false;
      }
    }

    const addedCount = tailSplit.lines.length - 1;
    if (addedCount > 0) {
      // If the previous tail ended inside a partial highlight page (even cleanly on `\n`),
      // invalidate that page's completion marker so newly appended lines on it get highlighted.
      if (prevCount % pageSize !== 0) {
        this.highlightedPages.delete(lastPage);
      }
      for (let i = 1; i < tailSplit.lines.length; i++) {
        this.rawLines.push(tailSplit.lines[i]);
      }
      this.lastLineStartOffsetValue = this.lastLineStartOffsetValue + tailSplit.lastLineStartOffset;
      this.notifyAdd(prevCount, addedCount);
    }
    return this.rawLines.length;
  }

  /**
   * Returns unhighlighted 0-based page indices covering `[firstIdx, lastIdx]` (plus lookahead).
   */
  public getUncoveredPages(
    firstIdx: number,
    lastIdx: number,
    pageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES
  ): number[] {
    if (this.rawLines.length === 0 || pageSize <= 0) {
      return [];
    }
    const clampedStart = Math.max(0, Math.min(this.rawLines.length - 1, firstIdx));
    const clampedEnd = Math.max(clampedStart, Math.min(this.rawLines.length - 1, lastIdx));
    const firstPage = Math.floor(clampedStart / pageSize);
    const lastPage = Math.floor(clampedEnd / pageSize);
    const pages: number[] = [];
    for (let p = firstPage; p <= lastPage; p++) {
      if (!this.highlightedPages.has(p)) {
        pages.push(p);
      }
    }
    return pages;
  }

  public isPageHighlighted(pageIdx: number): boolean {
    return this.highlightedPages.has(pageIdx);
  }

  public markPageHighlighted(pageIdx: number): void {
    this.highlightedPages.delete(pageIdx);
    this.highlightedPages.add(pageIdx);
    const pageSize = this.highlightPageSize > 0 ? this.highlightPageSize : ORBIT_CODE_HIGHLIGHT_PAGE_LINES;
    this.enforceHighlightedPagesLruCap(pageIdx, pageIdx, pageSize);
  }

  /**
   * Extracts a bounded code slice for page `pageIdx`, clipping any oversized minified line
   * safely on UTF-16 surrogate boundaries so Rust highlighting always completes in < 3 ms.
   */
  public buildPageCodeSlice(
    pageIdx: number,
    pageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES
  ): string {
    const start = pageIdx * pageSize;
    if (start < 0 || start >= this.rawLines.length) {
      return '';
    }
    const end = Math.min(this.rawLines.length, start + pageSize);
    const parts: string[] = [];
    for (let i = start; i < end; i++) {
      const raw = this.rawLines[i];
      parts.push(
        raw.length > MAX_DISPLAY_LINE_CHARS
          ? `${clipSafeUtf16(raw, MAX_DISPLAY_LINE_CHARS)}…`
          : raw
      );
    }
    return parts.join('\n');
  }

  /**
   * Applies Rust-highlighted lines for `pageIdx` and upgrades any currently mounted
   * `OrbitCodeLineItem` in-place via `@Trace`.
   */
  public applyHighlightedPage(
    pageIdx: number,
    lines: HighlightedLineDto[],
    pageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES
  ): void {
    const effectivePageSize = pageSize > 0 ? pageSize : ORBIT_CODE_HIGHLIGHT_PAGE_LINES;
    this.highlightPageSize = effectivePageSize;
    const start = pageIdx * effectivePageSize;
    // Refresh insertion order so `highlightedPages` maintains LRU recency.
    this.highlightedPages.delete(pageIdx);
    this.highlightedPages.add(pageIdx);
    for (let i = 0; i < lines.length; i++) {
      const idx0 = start + (lines[i].line_number - 1);
      if (idx0 < 0 || idx0 >= this.rawLines.length) {
        continue;
      }
      const rawTokens = lines[i].tokens;
      this.highlightedByIndex.set(idx0, rawTokens);
      const cached = this.itemCache.get(idx0);
      if (cached !== undefined) {
        cached.tokens = rawTokens;
        cached.highlighted = true;
      }
    }
    this.enforceHighlightedPagesLruCap(pageIdx, pageIdx, effectivePageSize);
  }

  private evictHighlightedPage(pageIdx: number, pageSize: number): void {
    this.highlightedPages.delete(pageIdx);
    const start = pageIdx * pageSize;
    const end = Math.min(this.rawLines.length, start + pageSize);
    for (let idx = start; idx < end; idx++) {
      this.highlightedByIndex.delete(idx);
    }
  }

  private enforceHighlightedPagesLruCap(
    protectFirstPage: number,
    protectLastPage: number,
    pageSize: number
  ): void {
    if (this.highlightedPages.size <= MAX_HIGHLIGHTED_PAGES_LRU) {
      return;
    }
    const overflowCount = this.highlightedPages.size - MAX_HIGHLIGHTED_PAGES_LRU;
    const toEvict: number[] = [];
    this.highlightedPages.forEach((p: number): void => {
      if (toEvict.length < overflowCount && (p < protectFirstPage || p > protectLastPage)) {
        toEvict.push(p);
      }
    });
    for (let i = 0; i < toEvict.length; i++) {
      this.evictHighlightedPage(toEvict[i], pageSize);
    }
  }

  /**
   * Keeps both the live `@ObservedV2` item cache and syntax highlight token cache strictly
   * O(viewport) even when scrolling through 100k-line / 16 MiB files.
   */
  public pruneDistantItemCache(firstIdx: number, lastIdx: number, keepRadius: number = 320): void {
    if (this.itemCache.size > keepRadius * 3) {
      const minKeep = Math.max(0, firstIdx - keepRadius);
      const maxKeep = lastIdx + keepRadius;
      const staleKeys: number[] = [];
      this.itemCache.forEach((_val: OrbitCodeLineItem, idx: number): void => {
        if (idx < minKeep || idx > maxKeep) {
          staleKeys.push(idx);
        }
      });
      for (let i = 0; i < staleKeys.length; i++) {
        this.itemCache.delete(staleKeys[i]);
      }
    }

    const pageSize = this.highlightPageSize > 0 ? this.highlightPageSize : ORBIT_CODE_HIGHLIGHT_PAGE_LINES;
    const hlKeepRadius = Math.max(keepRadius * 4, pageSize * 2);
    const maxHlEntries = Math.min(hlKeepRadius * 3, MAX_HIGHLIGHTED_PAGES_LRU * pageSize);
    if (this.highlightedByIndex.size > maxHlEntries || this.highlightedPages.size > MAX_HIGHLIGHTED_PAGES_LRU) {
      const minHlKeep = Math.max(0, firstIdx - hlKeepRadius);
      const maxHlKeep = lastIdx + hlKeepRadius;
      const minKeepPage = Math.floor(minHlKeep / pageSize);
      const maxKeepPage = Math.floor(maxHlKeep / pageSize);

      const stalePages: number[] = [];
      this.highlightedPages.forEach((p: number): void => {
        if (p < minKeepPage || p > maxKeepPage) {
          stalePages.push(p);
        }
      });
      for (let i = 0; i < stalePages.length; i++) {
        this.evictHighlightedPage(stalePages[i], pageSize);
      }

      if (this.highlightedByIndex.size > maxHlEntries) {
        const staleTokenKeys: number[] = [];
        this.highlightedByIndex.forEach((_val: HighlightedTokenDto[], idx: number): void => {
          if (idx < minHlKeep || idx > maxHlKeep) {
            staleTokenKeys.push(idx);
          }
        });
        for (let i = 0; i < staleTokenKeys.length; i++) {
          this.highlightedByIndex.delete(staleTokenKeys[i]);
        }
      }

      const visibleFirstPage = Math.floor(Math.max(0, firstIdx) / pageSize);
      const visibleLastPage = Math.floor(Math.max(0, lastIdx) / pageSize);
      this.enforceHighlightedPagesLruCap(visibleFirstPage, visibleLastPage, pageSize);
    }
  }

  private notifyAdd(index: number, count: number): void {
    if (count <= 0 || this.listeners.length === 0) {
      return;
    }
    const ops: DataOperation[] = [
      {
        type: DataOperationType.ADD,
        index: index,
        count: count
      }
    ];
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDatasetChange(ops);
    }
  }

  private notifyReload(): void {
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }
}
