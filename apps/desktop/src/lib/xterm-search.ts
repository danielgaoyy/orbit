import { isTextInputEvent, type ShortcutInput } from "./input-guards.ts";
import { escapeRegExp } from "./utils.ts";

export interface XtermBufferLineLike {
  readonly isWrapped?: boolean;
  readonly length?: number;
  getCell?(index: number): { getWidth(): number; getChars(): string } | undefined;
  translateToString(trimRight?: boolean, startColumn?: number, endColumn?: number): string;
}

export interface XtermBufferLike {
  readonly length: number;
  readonly baseY?: number;
  readonly viewportY?: number;
  getLine(y: number): XtermBufferLineLike | undefined;
}

export interface XtermSearchTarget {
  readonly cols: number;
  readonly rows: number;
  readonly buffer: { readonly active: XtermBufferLike };
  select(column: number, row: number, length: number): void;
  clearSelection(): void;
  scrollToLine(line: number): void;
}

export interface XtermSearchOptions {
  caseSensitive?: boolean;
  regex?: boolean;
  maxMatches?: number;
}

export interface XtermSearchMatch {
  /** 0-based buffer row index */
  row: number;
  /** 0-based character column on `row` */
  col: number;
  /** Match length in characters */
  length: number;
}

export interface XtermSearchResult {
  matches: XtermSearchMatch[];
  error: string | null;
  truncated: boolean;
}

export type XtermSearchShortcutAction = "open" | "next" | "prev" | "close" | null;

export interface XtermSearchShortcutEventLike extends ShortcutInput {
  key: string;
  metaKey: boolean;
  ctrlKey: boolean;
  shiftKey: boolean;
  altKey: boolean;
  isComposing?: boolean;
  defaultPrevented?: boolean;
}

export interface XtermSearchShortcutContext {
  isMac: boolean;
  terminalHasFocus: boolean;
  findOpen: boolean;
  inSearchInput: boolean;
}

/** Read one physical segment of a logical line, excluding xterm's
 * synthetic padding before a wide glyph. Offsets are cells, not UTF-16. */
function readBufferCells(buffer: XtermBufferLike, row: number, start = 0,
  visit?: (column: number, width: number) => void) {
  const line = buffer.getLine(row);
  if (!line) return { value: "", cols: 0 };
  const next = buffer.getLine(row + 1);
  const raw = line.translateToString(!next?.isWrapped, start);
  const cols = line.length ?? start + raw.length;
  let offset = 0;
  for (let x = start; x < cols && offset < raw.length; x++) {
    const cell = line.getCell?.(x);
    const size = cell?.getWidth() ?? 1;
    if (!size) continue;
    if (next?.isWrapped && x === cols - 1 && cell && !cell.getChars() &&
        next.getCell?.(0)?.getWidth() === 2) break;
    const chars = cell ? cell.getChars() || " " : raw[offset];
    if (visit) for (let i = 0; i < chars.length; i++) visit(x, size);
    offset += chars.length;
  }
  return { value: raw.slice(0, offset), cols };
}

/** Map UTF-16 offsets (including combined glyphs) to physical buffer cells. */
export function readLogicalLine(buffer: XtermBufferLike, row: number,
  bounds?: { startColumn: number; endRow: number }) {
  while (!bounds && row > 0 && buffer.getLine(row)?.isWrapped) row--;
  let nextRow = row;
  let text = "";
  const starts: number[] = [];
  const ends: number[] = [];
  const width = buffer.getLine(row)?.length ?? 0;
  let base = 0;
  do {
    const line = buffer.getLine(nextRow++);
    if (!line) break;
    const start = nextRow === row + 1 ? bounds?.startColumn ?? 0 : 0;
    const { value, cols } = readBufferCells(buffer, nextRow - 1, start, (x, size) => {
      starts.push(base + x);
      ends.push(base + x + size);
    });
    text += value;
    base += cols;
  } while (nextRow < buffer.length && (!bounds || nextRow <= bounds.endRow) &&
    buffer.getLine(nextRow)?.isWrapped);

  const stride = width || base || 1;
  function point(cell: number) {
    return { row: row + Math.floor(cell / stride), col: cell % stride };
  }
  function span(index: number, length: number) {
    const start = starts[index];
    return { ...point(start), length: ends[index + length - 1] - start };
  }
  function range(index: number, length: number) {
    const start = point(starts[index]);
    const end = point(ends[index + length - 1] - 1);
    return { start: { x: start.col + 1, y: start.row + 1 }, end: { x: end.col + 1, y: end.row + 1 } };
  }
  return { text, nextRow, span, range };
}

const DEFAULT_MAX_MATCHES = 2000;

/**
 * Pure, zero-dependency xterm buffer search engine.
 * Scans `buffer.active` lines incrementally with support for case sensitivity,
 * safe regex evaluation (never throws or infinite-loops on zero-width matches),
 * multiple matches per line, and bounded result count.
 */
export function searchXtermBuffer(
  buffer: XtermBufferLike,
  query: string,
  options: XtermSearchOptions = {},
): XtermSearchResult {
  if (!query) {
    return { matches: [], error: null, truncated: false };
  }

  const caseSensitive = Boolean(options.caseSensitive);
  const useRegex = Boolean(options.regex);
  const maxMatches = Math.max(1, options.maxMatches ?? DEFAULT_MAX_MATCHES);
  const matches: XtermSearchMatch[] = [];
  let truncated = false;

  let re: RegExp;
  try {
    re = new RegExp(useRegex ? query : escapeRegExp(query), caseSensitive ? "g" : "gi");
  } catch (err) {
    return { matches, error: err instanceof Error ? err.message : String(err), truncated };
  }
  for (let y = 0; y < buffer.length;) {
    const logical = readLogicalLine(buffer, y);
    y = logical.nextRow;
    for (const m of logical.text.matchAll(re)) {
      if (!m[0]) continue;
      matches.push(logical.span(m.index, m[0].length));
      if (matches.length >= maxMatches) {
        truncated = true;
        return { matches, error: null, truncated };
      }
    }
  }
  return { matches, error: null, truncated };
}

/**
 * Wrap-around index navigation for search matches. Returns `-1` when there are no matches.
 */
export function stepXtermMatchIndex(
  currentIndex: number,
  matchCount: number,
  delta: number,
): number {
  if (matchCount <= 0) return -1;
  const base = currentIndex < 0 || currentIndex >= matchCount ? 0 : currentIndex;
  return (((base + delta) % matchCount) + matchCount) % matchCount;
}

/**
 * Scroll the terminal viewport to reveal `match` and visually highlight its exact span.
 */
export function revealXtermMatch(
  term: XtermSearchTarget,
  match: XtermSearchMatch | null,
  { focus } = { focus: true },
): void {
  if (!focus) return;
  if (!match) {
    term.clearSelection();
    return;
  }
  const lead = Math.max(2, Math.floor(term.rows / 3));
  term.scrollToLine(Math.max(0, match.row - lead));
  term.select(match.col, match.row, match.length);
}

/**
 * Pure shortcut scope predicate for in-terminal search (`Cmd/Ctrl+F`, `Cmd/Ctrl+G`,
 * `Shift+Cmd/Ctrl+G`, `Enter`/`Shift+Enter`, `Escape`). Strictly requires focus inside
 * the terminal pane so it never hijacks global search or file viewer shortcuts.
 */
export function resolveXtermSearchShortcut(
  event: XtermSearchShortcutEventLike,
  ctx: XtermSearchShortcutContext,
): XtermSearchShortcutAction {
  if (event.defaultPrevented || isTextInputEvent(event, ctx.isMac) || !ctx.terminalHasFocus) {
    return null;
  }

  const mod = ctx.isMac ? event.metaKey : event.ctrlKey;
  const otherMod = ctx.isMac ? event.ctrlKey : event.metaKey;
  const keyLower = event.key.toLowerCase();

  if (mod && !otherMod && !event.altKey) {
    if (!event.shiftKey && keyLower === "f") {
      return "open";
    }
    if (ctx.findOpen && keyLower === "g") {
      return event.shiftKey ? "prev" : "next";
    }
    return null;
  }

  if (ctx.findOpen && !mod && !otherMod && !event.altKey) {
    if (event.key === "Escape" && !event.shiftKey) {
      return "close";
    }
    if (ctx.inSearchInput && event.key === "Enter") {
      return event.shiftKey ? "prev" : "next";
    }
  }

  return null;
}
