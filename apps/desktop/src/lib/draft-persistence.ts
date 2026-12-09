import { isValidHttpsReferenceUrl, shortWebUrlLabel } from "./inline-mentions.ts";
import { type ComposerInlineDirective, isComposerInlineDirective } from "./slash-commands.ts";
import type { RichMediaKind } from "@/lib/media-utils";

export const DRAFTS_STORAGE_KEY = "orbit.drafts.v1";
export const DRAFT_SCHEMA_VERSION = 1 as const;
export const DRAFT_SAVE_DEBOUNCE_MS = 350;
export const DRAFT_TTL_MS = 30 * 24 * 60 * 60 * 1000;
export const MAX_FUTURE_TIMESTAMP_SKEW_MS = 60_000;
export const MAX_TOTAL_DRAFT_BYTES = 512 * 1024;
export const MAX_ENTRY_DRAFT_BYTES = 128 * 1024;
export const MAX_PASTE_ATTACHMENT_BYTES = 64 * 1024;
export const MAX_TEXT_DRAFT_BYTES = 64 * 1024;
export const MAX_DIFF_QUOTE_CODE_BYTES = 16 * 1024;
export const MAX_PASTES_PER_SCOPE = 16;
export const MAX_QUOTES_PER_SCOPE = 32;
export const MAX_CONTEXT_ITEMS_PER_SCOPE = 32;
export const MAX_INLINE_MENTIONS_PER_SCOPE = 32;

const VALID_RICH_MEDIA_KINDS: ReadonlySet<RichMediaKind> = new Set<RichMediaKind>([
  "pdf",
  "audio",
  "video",
]);

const FORBIDDEN_KEYS = new Set(["__proto__", "constructor", "prototype"]);

const textEncoder = typeof TextEncoder !== "undefined" ? new TextEncoder() : null;

export interface PersistedPastedAttachment {
  id: string;
  label: string;
  filename?: string;
  lineCount: number;
  content: string;
}

export interface PersistedDiffQuote {
  id: string;
  path: string;
  lineNumber: number | null;
  code: string;
}

export type PersistedContextItem =
  | {
      id: string;
      kind: "image";
      filename: string;
      path: string;
      previewUrl: string;
      sizeBytes: number;
      stagedHostId?: string;
    }
  | {
      id: string;
      kind: "file";
      path: string;
      filename?: string;
      sizeBytes?: number;
      stagedHostId?: string;
      mediaKind?: RichMediaKind;
      mimeType?: string;
      pdfPageCount?: number | null;
    }
  | {
      id: string;
      kind: "git_diff";
      staged: boolean;
      label: string;
    }
  | {
      id: string;
      kind: "terminal_output";
      label: string;
      lineCount: number;
      content: string;
    }
  | {
      id: string;
      kind: "code_symbol";
      path: string;
      startLine: number;
      endLine: number;
      symbolName: string;
      symbolKind: string;
      signature?: string | null;
      container?: string | null;
      language: string;
      snippet?: string | null;
    }
  | {
      id: string;
      kind: "skill";
      slug: string;
      label: string;
      description?: string;
    }
  | {
      id: string;
      kind: "dom_element";
      selector: string;
      tag: string;
      textPreview: string;
      attributes: Record<string, string>;
      computedBox?: { x: number; y: number; width: number; height: number } | null;
      outerHtmlExcerpt: string;
      pageUrl: string;
    }
  | {
      id: string;
      kind: "folder";
      path: string;
      fileCount: number;
      treeSummary?: string | null;
    }
  | {
      id: string;
      kind: "pr";
      number: number;
      title: string;
      url?: string | null;
      state?: string | null;
      headRef?: string | null;
      baseRef?: string | null;
      summary?: string | null;
    }
  | {
      id: string;
      kind: "web";
      url: string;
      label: string;
    };

export type PersistedInlineMention =
  | { token: string; kind: "file"; path: string }
  | { token: string; kind: "git_diff"; staged: boolean; label: string }
  | {
      token: string;
      kind: "terminal_output";
      label: string;
      lineCount: number;
      content: string;
    }
  | {
      token: string;
      kind: "code_symbol";
      path: string;
      startLine: number;
      endLine: number;
      symbolName: string;
      symbolKind: string;
      signature?: string | null;
      container?: string | null;
      language: string;
    }
  | {
      token: string;
      kind: "folder";
      path: string;
      fileCount: number;
    }
  | {
      token: string;
      kind: "pr";
      number: number;
      title: string;
      url?: string | null;
      state?: string | null;
      headRef?: string | null;
      baseRef?: string | null;
      summary?: string | null;
    }
  | {
      token: string;
      kind: "web";
      url: string;
      label: string;
    };

export interface PersistedScopeDraft {
  updatedAt: number;
  text?: string;
  pastedAttachments?: PersistedPastedAttachment[];
  diffQuotes?: PersistedDiffQuote[];
  contextItems?: PersistedContextItem[];
  inlineMentions?: PersistedInlineMention[];
  slashDirective?: ComposerInlineDirective;
  sideQuestionDraft?: string;
}

export interface PersistedDraftPayloadV1 {
  version: typeof DRAFT_SCHEMA_VERSION;
  drafts: Record<string, PersistedScopeDraft>;
}

export interface SerializedDraftPayload {
  payload: PersistedDraftPayloadV1;
  json: string | null;
  keptKeys: string[];
  evictedKeys: string[];
}

export interface DraftStateSlices {
  composerDrafts: Record<string, string>;
  pastedAttachments: Record<string, PersistedPastedAttachment[]>;
  diffQuotes: Record<string, PersistedDiffQuote[]>;
  contextItems?: Record<string, readonly unknown[]>;
  inlineMentions?: Record<string, readonly unknown[]>;
  slashDirectives: Record<string, ComposerInlineDirective | null>;
  sideQuestionDrafts: Record<string, string>;
}

export interface HydratedDraftSlices
  extends Omit<DraftStateSlices, "contextItems" | "inlineMentions"> {
  contextItems: Record<string, PersistedContextItem[]>;
  inlineMentions: Record<string, PersistedInlineMention[]>;
  updatedAtByScope: Record<string, number>;
  prunedCount: number;
}

export interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

export interface WindowEventTargetLike {
  addEventListener(type: string, listener: EventListenerOrEventListenerObject): void;
  removeEventListener(type: string, listener: EventListenerOrEventListenerObject): void;
}

export interface DocumentEventTargetLike extends WindowEventTargetLike {
  readonly visibilityState: DocumentVisibilityState;
}

export interface DraftBudgetOptions {
  nowMs?: number;
  ttlMs?: number;
  maxTotalBytes?: number;
  maxEntryBytes?: number;
  maxPasteBytes?: number;
  maxTextBytes?: number;
  maxQuoteCodeBytes?: number;
  maxPastesPerScope?: number;
  maxQuotesPerScope?: number;
}

export interface DraftPersistenceOptions extends Omit<DraftBudgetOptions, "nowMs"> {
  storage?: StorageLike | null;
  storageKey?: string;
  debounceMs?: number;
  now?: () => number;
  windowTarget?: WindowEventTargetLike | null;
  documentTarget?: DocumentEventTargetLike | null;
  onPersistPayload?: (payloadJson: string | null) => void;
}

export interface DraftPersistenceController {
  hydrate(excludeScopes?: ReadonlySet<string> | Record<string, unknown>): HydratedDraftSlices;
  markDirty(scopeKeys: string | Iterable<string>): void;
  removeScopes(scopeKeys: Iterable<string>, flushImmediately?: boolean): void;
  flushNow(force?: boolean): void;
  exportUpdatedAtByScope(): Record<string, number>;
  restoreUpdatedAtByScope(map: Record<string, number>): void;
  dispose(): void;
}

interface ResolvedBudget {
  ttlMs: number;
  maxTotalBytes: number;
  maxEntryBytes: number;
  maxPasteBytes: number;
  maxTextBytes: number;
  maxQuoteCodeBytes: number;
  maxPastesPerScope: number;
  maxQuotesPerScope: number;
}

function resolveBudget(options?: DraftBudgetOptions): ResolvedBudget {
  const maxTotalBytes = Math.max(256, options?.maxTotalBytes ?? MAX_TOTAL_DRAFT_BYTES);
  const maxEntryBytes = Math.min(
    maxTotalBytes,
    Math.max(128, options?.maxEntryBytes ?? MAX_ENTRY_DRAFT_BYTES),
  );
  return {
    ttlMs: Math.max(0, options?.ttlMs ?? DRAFT_TTL_MS),
    maxTotalBytes,
    maxEntryBytes,
    maxPasteBytes: Math.min(
      maxEntryBytes,
      Math.max(64, options?.maxPasteBytes ?? MAX_PASTE_ATTACHMENT_BYTES),
    ),
    maxTextBytes: Math.min(
      maxEntryBytes,
      Math.max(64, options?.maxTextBytes ?? MAX_TEXT_DRAFT_BYTES),
    ),
    maxQuoteCodeBytes: Math.min(
      maxEntryBytes,
      Math.max(64, options?.maxQuoteCodeBytes ?? MAX_DIFF_QUOTE_CODE_BYTES),
    ),
    maxPastesPerScope: Math.max(1, options?.maxPastesPerScope ?? MAX_PASTES_PER_SCOPE),
    maxQuotesPerScope: Math.max(1, options?.maxQuotesPerScope ?? MAX_QUOTES_PER_SCOPE),
  };
}

export function utf8ByteLength(str: string): number {
  if (str.length === 0) return 0;
  if (textEncoder) {
    return textEncoder.encode(str).byteLength;
  }
  let bytes = 0;
  for (let i = 0; i < str.length; ) {
    const cp = str.codePointAt(i) ?? 0;
    if (cp <= 0x7f) bytes += 1;
    else if (cp <= 0x7ff) bytes += 2;
    else if (cp <= 0xffff) bytes += 3;
    else bytes += 4;
    i += cp > 0xffff ? 2 : 1;
  }
  return bytes;
}

/**
 * Truncate a string so its UTF-8 byte length is at most `maxBytes` without splitting
 * UTF-16 surrogate pairs.
 */
export function truncateUtf8(str: string, maxBytes: number): string {
  if (maxBytes <= 0 || str.length === 0) return "";
  if (str.length * 3 <= maxBytes || utf8ByteLength(str) <= maxBytes) {
    return str;
  }
  let bytes = 0;
  let endIndex = 0;
  for (let i = 0; i < str.length; ) {
    const cp = str.codePointAt(i) ?? 0;
    const step = cp > 0xffff ? 2 : 1;
    const cost = cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
    if (bytes + cost > maxBytes) break;
    bytes += cost;
    i += step;
    endIndex = i;
  }
  return str.slice(0, endIndex);
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isValidScopeKey(key: unknown): key is string {
  return typeof key === "string" && key.length > 0 && !FORBIDDEN_KEYS.has(key);
}


function trimStr(v: unknown, maxBytes: number): string | undefined {
  return typeof v === "string" && v.trim().length > 0 ? truncateUtf8(v.trim(), maxBytes) : undefined;
}

function rawStr(v: unknown, maxBytes: number): string | undefined {
  return typeof v === "string" && v.length > 0 ? truncateUtf8(v, maxBytes) : undefined;
}

function finiteInt(v: unknown, min = 0): number | undefined {
  return typeof v === "number" && Number.isFinite(v) && v >= min ? Math.floor(v) : undefined;
}

function normalizePastedAttachment(
  raw: unknown,
  maxPasteBytes: number,
): PersistedPastedAttachment | null {
  if (!isPlainRecord(raw)) return null;
  const id = rawStr(raw.id, 128);
  if (!id || typeof raw.content !== "string" || raw.content.length === 0) return null;
  if (utf8ByteLength(raw.content) > maxPasteBytes) return null;
  const lineCount = finiteInt(raw.lineCount, 1) ?? raw.content.split("\n").length;
  const label = rawStr(raw.label, 512) ?? `Pasted text · ${lineCount} lines`;
  const filename = rawStr(raw.filename, 512);
  return { id, label, lineCount, content: raw.content, ...(filename ? { filename } : {}) };
}

function normalizeDiffQuote(
  raw: unknown,
  maxQuoteCodeBytes: number,
): PersistedDiffQuote | null {
  if (!isPlainRecord(raw)) return null;
  const id = rawStr(raw.id, 128);
  const path = rawStr(raw.path, 1024);
  if (!id || !path || typeof raw.code !== "string") return null;
  const lineNumber =
    typeof raw.lineNumber === "number" && Number.isFinite(raw.lineNumber)
      ? Math.floor(raw.lineNumber)
      : null;
  return { id, path, lineNumber, code: truncateUtf8(raw.code, maxQuoteCodeBytes) };
}

function normalizePrPayload(raw: Record<string, unknown>) {
  const number = finiteInt(raw.number, 1);
  const title = trimStr(raw.title, 256);
  if (!number || !title) return null;
  const url =
    typeof raw.url === "string" && isValidHttpsReferenceUrl(raw.url)
      ? truncateUtf8(raw.url.trim(), 1024)
      : undefined;
  const state = trimStr(raw.state, 32);
  const headRef = trimStr(raw.headRef, 256);
  const baseRef = trimStr(raw.baseRef, 256);
  const summary = trimStr(raw.summary, 4096);
  return {
    kind: "pr" as const,
    number,
    title,
    ...(url ? { url } : {}),
    ...(state ? { state } : {}),
    ...(headRef ? { headRef } : {}),
    ...(baseRef ? { baseRef } : {}),
    ...(summary ? { summary } : {}),
  };
}

function normalizeSymbolPayload(raw: Record<string, unknown>) {
  const path = trimStr(raw.path, 1024);
  const symbolName = trimStr(raw.symbolName, 256);
  if (
    !path ||
    !symbolName ||
    typeof raw.startLine !== "number" ||
    !Number.isFinite(raw.startLine) ||
    typeof raw.endLine !== "number" ||
    !Number.isFinite(raw.endLine)
  ) {
    return null;
  }
  const signature = rawStr(raw.signature, 512);
  const container = rawStr(raw.container, 256);
  return {
    kind: "code_symbol" as const,
    path,
    startLine: Math.max(1, Math.floor(raw.startLine)),
    endLine: Math.max(1, Math.floor(raw.endLine)),
    symbolName,
    symbolKind: trimStr(raw.symbolKind, 64) ?? "symbol",
    language: trimStr(raw.language, 64) ?? "text",
    ...(signature ? { signature } : {}),
    ...(container ? { container } : {}),
  };
}

function normalizeTerminalPayload(raw: Record<string, unknown>, maxPasteBytes: number) {
  if (typeof raw.content !== "string" || raw.content.length === 0) return null;
  if (utf8ByteLength(raw.content) > maxPasteBytes) return null;
  const lineCount = finiteInt(raw.lineCount, 1) ?? raw.content.split("\n").length;
  return {
    kind: "terminal_output" as const,
    label: trimStr(raw.label, 256) ?? `Terminal · ${lineCount} lines`,
    lineCount,
    content: raw.content,
  };
}

function normalizeWebPayload(raw: Record<string, unknown>) {
  if (typeof raw.url !== "string" || !isValidHttpsReferenceUrl(raw.url)) return null;
  const url = truncateUtf8(raw.url.trim(), 2048);
  return { kind: "web" as const, url, label: trimStr(raw.label, 128) ?? shortWebUrlLabel(url) };
}

function normalizeGitDiffPayload(raw: Record<string, unknown>) {
  if (typeof raw.staged !== "boolean") return null;
  return {
    kind: "git_diff" as const,
    staged: raw.staged,
    label: trimStr(raw.label, 256) ?? (raw.staged ? "Staged Diff" : "Working Tree Diff"),
  };
}

function normalizeContextItem(
  raw: unknown,
  maxPasteBytes: number,
  maxQuoteCodeBytes: number,
): PersistedContextItem | null {
  if (!isPlainRecord(raw)) return null;
  const id = rawStr(raw.id, 128);
  if (!id) return null;

  switch (raw.kind) {
    case "image": {
      const path = trimStr(raw.path, 2048);
      if (!path) return null;
      const stagedHostId = trimStr(raw.stagedHostId, 256);
      return {
        id,
        kind: "image",
        filename: trimStr(raw.filename, 512) ?? (path.split(/[\\/]/).pop() || "image.png"),
        path,
        previewUrl: "",
        sizeBytes: finiteInt(raw.sizeBytes, 0) ?? 0,
        ...(stagedHostId ? { stagedHostId } : {}),
      };
    }
    case "file": {
      const path = trimStr(raw.path, 2048);
      if (!path) return null;
      const filename = trimStr(raw.filename, 512);
      const sizeBytes = finiteInt(raw.sizeBytes, 0);
      const stagedHostId = trimStr(raw.stagedHostId, 256);
      const mediaKind =
        typeof raw.mediaKind === "string" && VALID_RICH_MEDIA_KINDS.has(raw.mediaKind as RichMediaKind)
          ? (raw.mediaKind as RichMediaKind)
          : undefined;
      const mimeType = trimStr(raw.mimeType, 128);
      const pdfPageCount = finiteInt(raw.pdfPageCount, 0);
      return {
        id,
        kind: "file",
        path,
        ...(filename ? { filename } : {}),
        ...(sizeBytes !== undefined ? { sizeBytes } : {}),
        ...(stagedHostId ? { stagedHostId } : {}),
        ...(mediaKind ? { mediaKind } : {}),
        ...(mimeType ? { mimeType } : {}),
        ...(pdfPageCount !== undefined ? { pdfPageCount } : {}),
      };
    }
    case "git_diff": {
      const base = normalizeGitDiffPayload(raw);
      return base ? { id, ...base } : null;
    }
    case "terminal_output": {
      const base = normalizeTerminalPayload(raw, maxPasteBytes);
      return base ? { id, ...base } : null;
    }
    case "code_symbol": {
      const base = normalizeSymbolPayload(raw);
      if (!base) return null;
      const snippet = rawStr(raw.snippet, maxQuoteCodeBytes);
      return { id, ...base, ...(snippet ? { snippet } : {}) };
    }
    case "skill": {
      const slug = trimStr(raw.slug, 128);
      if (!slug) return null;
      const description = trimStr(raw.description, 256);
      return {
        id,
        kind: "skill",
        slug,
        label: trimStr(raw.label, 128) ?? slug,
        ...(description ? { description } : {}),
      };
    }
    case "dom_element": {
      const selector = trimStr(raw.selector, 240);
      if (!selector) return null;
      const attributes: Record<string, string> = {};
      if (isPlainRecord(raw.attributes)) {
        let count = 0;
        for (const [k, v] of Object.entries(raw.attributes)) {
          if (count >= 20) break;
          if (typeof v === "string") {
            attributes[truncateUtf8(k, 64)] = truncateUtf8(v, 200);
            count += 1;
          }
        }
      }
      const box = isPlainRecord(raw.computedBox) ? raw.computedBox : null;
      const computedBox =
        box &&
        ["x", "y", "width", "height"].every(
          (k) => typeof box[k] === "number" && Number.isFinite(box[k]),
        )
          ? {
              x: box.x as number,
              y: box.y as number,
              width: box.width as number,
              height: box.height as number,
            }
          : null;
      return {
        id,
        kind: "dom_element",
        selector,
        tag: trimStr(raw.tag, 48) ?? "element",
        textPreview: typeof raw.textPreview === "string" ? truncateUtf8(raw.textPreview, 240) : "",
        attributes,
        computedBox,
        outerHtmlExcerpt:
          typeof raw.outerHtmlExcerpt === "string" ? truncateUtf8(raw.outerHtmlExcerpt, 600) : "",
        pageUrl: typeof raw.pageUrl === "string" ? truncateUtf8(raw.pageUrl, 512) : "",
      };
    }
    case "folder": {
      const path = trimStr(raw.path, 1024);
      if (!path) return null;
      const treeSummary = rawStr(raw.treeSummary, maxQuoteCodeBytes);
      return {
        id,
        kind: "folder",
        path,
        fileCount: finiteInt(raw.fileCount, 0) ?? 0,
        ...(treeSummary ? { treeSummary } : {}),
      };
    }
    case "pr": {
      const base = normalizePrPayload(raw);
      return base ? { id, ...base } : null;
    }
    case "web": {
      const base = normalizeWebPayload(raw);
      return base ? { id, ...base } : null;
    }
    default:
      return null;
  }
}

function normalizeInlineMention(
  raw: unknown,
  maxPasteBytes: number,
): PersistedInlineMention | null {
  if (!isPlainRecord(raw)) return null;
  const token = trimStr(raw.token, 2048);
  if (!token) return null;
  switch (raw.kind) {
    case "file": {
      const path = trimStr(raw.path, 2048);
      return path ? { token, kind: "file", path } : null;
    }
    case "git_diff": {
      const base = normalizeGitDiffPayload(raw);
      return base ? { token, ...base } : null;
    }
    case "terminal_output": {
      const base = normalizeTerminalPayload(raw, maxPasteBytes);
      return base ? { token, ...base } : null;
    }
    case "code_symbol": {
      const base = normalizeSymbolPayload(raw);
      return base ? { token, ...base } : null;
    }
    case "folder": {
      const path = trimStr(raw.path, 1024);
      return path ? { token, kind: "folder", path, fileCount: finiteInt(raw.fileCount, 0) ?? 0 } : null;
    }
    case "pr": {
      const base = normalizePrPayload(raw);
      return base ? { token, ...base } : null;
    }
    case "web": {
      const base = normalizeWebPayload(raw);
      return base ? { token, ...base } : null;
    }
    default:
      return null;
  }
}

function isScopeDraftPopulated(entry: PersistedScopeDraft): boolean {
  if (entry.text && entry.text.trim().length > 0) return true;
  if (entry.sideQuestionDraft && entry.sideQuestionDraft.trim().length > 0) return true;
  if (entry.slashDirective) return true;
  if (entry.pastedAttachments && entry.pastedAttachments.length > 0) return true;
  if (entry.diffQuotes && entry.diffQuotes.length > 0) return true;
  if (entry.contextItems && entry.contextItems.length > 0) return true;
  if (entry.inlineMentions && entry.inlineMentions.length > 0) return true;
  return false;
}

function estimateEntryRecordBytes(scopeKey: string, entry: PersistedScopeDraft): number {
  return utf8ByteLength(JSON.stringify(scopeKey)) + 1 + utf8ByteLength(JSON.stringify(entry)) + 1;
}

function collectNormalized<T>(
  raw: unknown,
  normalize: (item: unknown) => T | null,
  maxItems?: number,
  dedupKey?: (item: T) => string,
): { items: T[]; hadInvalid: boolean } {
  if (!Array.isArray(raw)) return { items: [], hadInvalid: true };
  const items: T[] = [];
  const seen = dedupKey ? new Set<string>() : null;
  let hadInvalid = false;
  for (const el of raw) {
    const norm = normalize(el);
    if (!norm) {
      hadInvalid = true;
      continue;
    }
    if (seen && dedupKey) {
      const k = dedupKey(norm);
      if (seen.has(k)) continue;
      seen.add(k);
    }
    items.push(norm);
  }
  if (maxItems !== undefined && items.length > maxItems) {
    items.splice(0, items.length - maxItems);
  }
  return { items, hadInvalid };
}

function capScopeDraftToBudget(
  scopeKey: string,
  entry: PersistedScopeDraft,
  budget: ResolvedBudget,
): PersistedScopeDraft | null {
  const next: PersistedScopeDraft = { updatedAt: entry.updatedAt };
  const capText = (v?: string) => {
    if (!v || !v.trim()) return undefined;
    const capped = truncateUtf8(v, budget.maxTextBytes);
    return capped.trim() ? capped : undefined;
  };
  const cappedText = capText(entry.text);
  if (cappedText) next.text = cappedText;
  const cappedSq = capText(entry.sideQuestionDraft);
  if (cappedSq) next.sideQuestionDraft = cappedSq;
  if (entry.slashDirective && isComposerInlineDirective(entry.slashDirective)) {
    next.slashDirective = entry.slashDirective;
  }
  if (entry.pastedAttachments?.length) {
    const { items } = collectNormalized(
      entry.pastedAttachments,
      (p) => normalizePastedAttachment(p, budget.maxPasteBytes),
      budget.maxPastesPerScope,
    );
    if (items.length) next.pastedAttachments = items;
  }
  if (entry.diffQuotes?.length) {
    const { items } = collectNormalized(
      entry.diffQuotes,
      (q) => normalizeDiffQuote(q, budget.maxQuoteCodeBytes),
      budget.maxQuotesPerScope,
    );
    if (items.length) next.diffQuotes = items;
  }
  if (entry.contextItems?.length) {
    const { items } = collectNormalized(
      entry.contextItems,
      (c) => normalizeContextItem(c, budget.maxPasteBytes, budget.maxQuoteCodeBytes),
      MAX_CONTEXT_ITEMS_PER_SCOPE,
    );
    if (items.length) next.contextItems = items;
  }
  if (entry.inlineMentions?.length) {
    const { items } = collectNormalized(
      entry.inlineMentions,
      (m) => normalizeInlineMention(m, budget.maxPasteBytes),
      MAX_INLINE_MENTIONS_PER_SCOPE,
      (m) => m.token,
    );
    if (items.length) next.inlineMentions = items;
  }

  if (!isScopeDraftPopulated(next)) return null;

  const shedArray = <K extends "pastedAttachments" | "diffQuotes" | "contextItems" | "inlineMentions">(
    field: K,
    preferKind?: string,
  ): boolean => {
    const arr = next[field] as Array<{ kind?: string }> | undefined;
    if (!arr?.length) return false;
    const idx = preferKind ? arr.findIndex((x) => x.kind === preferKind) : -1;
    if (idx >= 0) arr.splice(idx, 1);
    else arr.shift();
    if (arr.length === 0) delete next[field];
    return true;
  };

  while (true) {
    const currentBytes = estimateEntryRecordBytes(scopeKey, next);
    if (currentBytes <= budget.maxEntryBytes) break;
    if (
      shedArray("pastedAttachments") ||
      shedArray("diffQuotes") ||
      shedArray("contextItems", "terminal_output") ||
      shedArray("inlineMentions", "terminal_output")
    ) {
      continue;
    }
    const textBytes = next.text ? utf8ByteLength(next.text) : 0;
    const sqBytes = next.sideQuestionDraft ? utf8ByteLength(next.sideQuestionDraft) : 0;
    if (textBytes === 0 && sqBytes === 0) return null;
    const excessBytes = currentBytes - budget.maxEntryBytes;
    const field = sqBytes >= textBytes && next.sideQuestionDraft ? "sideQuestionDraft" : "text";
    const shortened = truncateUtf8(next[field]!, Math.max(0, (field === "text" ? textBytes : sqBytes) - excessBytes));
    if (!shortened.trim()) delete next[field];
    else next[field] = shortened;
  }

  return isScopeDraftPopulated(next) ? next : null;
}

function emptyHydratedSlices(prunedCount = 0): HydratedDraftSlices {
  return {
    composerDrafts: {},
    pastedAttachments: {},
    diffQuotes: {},
    contextItems: {},
    inlineMentions: {},
    slashDirectives: {},
    sideQuestionDrafts: {},
    updatedAtByScope: {},
    prunedCount,
  };
}

export function hasNonEmptyScopeDraft(slices: DraftStateSlices, scopeKey: string): boolean {
  if (!scopeKey) return false;
  if ((slices.composerDrafts[scopeKey] ?? "").trim().length > 0) return true;
  if ((slices.pastedAttachments[scopeKey]?.length ?? 0) > 0) return true;
  if ((slices.diffQuotes[scopeKey]?.length ?? 0) > 0) return true;
  const ctxs = slices.contextItems?.[scopeKey];
  if (Array.isArray(ctxs) && ctxs.length > 0) {
    for (const raw of ctxs) {
      if (isPlainRecord(raw)) {
        if (raw.kind === "image" || raw.kind === "file") {
          if (typeof raw.path === "string" && raw.path.trim().length > 0) return true;
        } else if (typeof raw.kind === "string") {
          return true;
        }
      }
    }
  }
  const inlines = slices.inlineMentions?.[scopeKey];
  if (Array.isArray(inlines) && inlines.length > 0) {
    for (const raw of inlines) {
      if (isPlainRecord(raw) && typeof raw.token === "string" && raw.token.trim().length > 0) {
        return true;
      }
    }
  }
  if (slices.slashDirectives[scopeKey]) return true;
  if ((slices.sideQuestionDrafts[scopeKey] ?? "").trim().length > 0) return true;
  return false;
}

const EMPTY_PAYLOAD_BYTES = utf8ByteLength(
  JSON.stringify({ version: DRAFT_SCHEMA_VERSION, drafts: {} }),
);

function normalizeTimestamp(raw: number, nowMs: number): number {
  return raw > nowMs + MAX_FUTURE_TIMESTAMP_SKEW_MS ? nowMs : raw;
}

function evictLruToBudget(
  drafts: Record<string, PersistedScopeDraft>,
  maxTotalBytes: number,
): SerializedDraftPayload {
  const keys = Object.keys(drafts);
  if (keys.length === 0) {
    return {
      payload: { version: DRAFT_SCHEMA_VERSION, drafts: {} },
      json: null,
      keptKeys: [],
      evictedKeys: [],
    };
  }

  const working: Record<string, PersistedScopeDraft> = { ...drafts };
  let payload: PersistedDraftPayloadV1 = { version: DRAFT_SCHEMA_VERSION, drafts: working };
  let json = JSON.stringify(payload);
  if (utf8ByteLength(json) <= maxTotalBytes) {
    return { payload, json, keptKeys: keys, evictedKeys: [] };
  }

  // Pre-measure per-entry serialized UTF-8 byte sizes once (O(N)) to avoid O(N^2) re-stringification.
  const entryBytes = new Map<string, number>();
  let estimatedBytes = EMPTY_PAYLOAD_BYTES + Math.max(0, keys.length - 1);
  for (const key of keys) {
    const size =
      utf8ByteLength(JSON.stringify(key)) + 1 + utf8ByteLength(JSON.stringify(working[key]));
    entryBytes.set(key, size);
    estimatedBytes += size;
  }

  // Sort oldest-first by `updatedAt` (deterministic lexicographical tie-break) for LRU eviction.
  const orderedOldestFirst = keys.slice().sort((a, b) => {
    const diff = working[a].updatedAt - working[b].updatedAt;
    return diff !== 0 ? diff : a.localeCompare(b);
  });

  const evictedKeys: string[] = [];
  let remainingCount = orderedOldestFirst.length;
  let nextIdx = 0;

  while (nextIdx < orderedOldestFirst.length && estimatedBytes > maxTotalBytes) {
    const oldestKey = orderedOldestFirst[nextIdx++];
    delete working[oldestKey];
    evictedKeys.push(oldestKey);
    remainingCount -= 1;
    if (remainingCount === 0) {
      return {
        payload: { version: DRAFT_SCHEMA_VERSION, drafts: {} },
        json: null,
        keptKeys: [],
        evictedKeys,
      };
    }
    estimatedBytes -= (entryBytes.get(oldestKey) ?? 0) + 1;
  }

  // Verify exact serialized payload once (with defensive fallback if still over budget).
  payload = { version: DRAFT_SCHEMA_VERSION, drafts: working };
  json = JSON.stringify(payload);
  while (utf8ByteLength(json) > maxTotalBytes) {
    if (nextIdx >= orderedOldestFirst.length) {
      return {
        payload: { version: DRAFT_SCHEMA_VERSION, drafts: {} },
        json: null,
        keptKeys: [],
        evictedKeys,
      };
    }
    const oldestKey = orderedOldestFirst[nextIdx++];
    delete working[oldestKey];
    evictedKeys.push(oldestKey);
    remainingCount -= 1;
    if (remainingCount === 0) {
      return {
        payload: { version: DRAFT_SCHEMA_VERSION, drafts: {} },
        json: null,
        keptKeys: [],
        evictedKeys,
      };
    }
    payload = { version: DRAFT_SCHEMA_VERSION, drafts: working };
    json = JSON.stringify(payload);
  }

  return { payload, json, keptKeys: Object.keys(working), evictedKeys };
}

function isReadonlyMap<K, V>(value: unknown): value is ReadonlyMap<K, V> {
  return value instanceof Map;
}

function isReadonlySet<T>(value: unknown): value is ReadonlySet<T> {
  return value instanceof Set;
}

export function buildSerializedDraftPayload(
  slices: DraftStateSlices,
  updatedAtByScope: ReadonlyMap<string, number> | Record<string, number>,
  options?: DraftBudgetOptions,
): SerializedDraftPayload {
  const nowMs = options?.nowMs ?? Date.now();
  const budget = resolveBudget(options);

  const scopeKeys = new Set<string>();
  for (const k of Object.keys(slices.composerDrafts)) scopeKeys.add(k);
  for (const k of Object.keys(slices.pastedAttachments)) scopeKeys.add(k);
  for (const k of Object.keys(slices.diffQuotes)) scopeKeys.add(k);
  if (slices.contextItems) {
    for (const k of Object.keys(slices.contextItems)) scopeKeys.add(k);
  }
  if (slices.inlineMentions) {
    for (const k of Object.keys(slices.inlineMentions)) scopeKeys.add(k);
  }
  for (const k of Object.keys(slices.slashDirectives)) scopeKeys.add(k);
  for (const k of Object.keys(slices.sideQuestionDrafts)) scopeKeys.add(k);

  const getTimestamp = (key: string): number => {
    const raw = isReadonlyMap<string, number>(updatedAtByScope)
      ? updatedAtByScope.get(key)
      : updatedAtByScope[key];
    if (typeof raw !== "number" || !Number.isFinite(raw) || raw <= 0) {
      return nowMs;
    }
    return normalizeTimestamp(raw, nowMs);
  };

  const drafts: Record<string, PersistedScopeDraft> = {};
  for (const key of scopeKeys) {
    if (!isValidScopeKey(key)) continue;
    if (!hasNonEmptyScopeDraft(slices, key)) continue;

    const updatedAt = getTimestamp(key);
    if (nowMs - updatedAt > budget.ttlMs) continue;

    const candidate: PersistedScopeDraft = { updatedAt };
    const text = slices.composerDrafts[key];
    if (typeof text === "string" && text.trim().length > 0) {
      candidate.text = text;
    }
    const pastes = slices.pastedAttachments[key];
    if (Array.isArray(pastes) && pastes.length > 0) {
      candidate.pastedAttachments = pastes;
    }
    const quotes = slices.diffQuotes[key];
    if (Array.isArray(quotes) && quotes.length > 0) {
      candidate.diffQuotes = quotes;
    }
    const contexts = slices.contextItems?.[key];
    if (Array.isArray(contexts) && contexts.length > 0) {
      const normalizedContexts: PersistedContextItem[] = [];
      for (const rawCtx of contexts) {
        const normalized = normalizeContextItem(
          rawCtx,
          budget.maxPasteBytes,
          budget.maxQuoteCodeBytes,
        );
        if (normalized) normalizedContexts.push(normalized);
      }
      if (normalizedContexts.length > 0) {
        candidate.contextItems = normalizedContexts;
      }
    }
    const inlineMentions = slices.inlineMentions?.[key];
    if (Array.isArray(inlineMentions) && inlineMentions.length > 0) {
      const normalizedInline: PersistedInlineMention[] = [];
      for (const rawMention of inlineMentions) {
        const normalized = normalizeInlineMention(rawMention, budget.maxPasteBytes);
        if (normalized) normalizedInline.push(normalized);
      }
      if (normalizedInline.length > 0) {
        candidate.inlineMentions = normalizedInline;
      }
    }
    const directive = slices.slashDirectives[key];
    if (isComposerInlineDirective(directive)) {
      candidate.slashDirective = directive;
    }
    const sideDraft = slices.sideQuestionDrafts[key];
    if (typeof sideDraft === "string" && sideDraft.trim().length > 0) {
      candidate.sideQuestionDraft = sideDraft;
    }

    const capped = capScopeDraftToBudget(key, candidate, budget);
    if (capped) {
      drafts[key] = capped;
    }
  }

  return evictLruToBudget(drafts, budget.maxTotalBytes);
}

export function buildPersistedDraftPayload(
  slices: DraftStateSlices,
  updatedAtByScope: ReadonlyMap<string, number> | Record<string, number>,
  options?: DraftBudgetOptions,
): PersistedDraftPayloadV1 {
  return buildSerializedDraftPayload(slices, updatedAtByScope, options).payload;
}

export function parseAndValidatePersistedDrafts(
  raw: string | null,
  options?: DraftBudgetOptions & {
    excludeScopes?: ReadonlySet<string> | Record<string, unknown>;
  },
): HydratedDraftSlices {
  if (raw === null || raw.length === 0) {
    return emptyHydratedSlices(0);
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return emptyHydratedSlices(1);
  }

  if (!isPlainRecord(parsed)) {
    return emptyHydratedSlices(1);
  }
  if (parsed.version !== DRAFT_SCHEMA_VERSION || !isPlainRecord(parsed.drafts)) {
    return emptyHydratedSlices(1);
  }

  const nowMs = options?.nowMs ?? Date.now();
  const budget = resolveBudget(options);
  const excludeScopes = options?.excludeScopes;
  const isExcluded = (key: string): boolean => {
    if (!excludeScopes) return false;
    if (isReadonlySet<string>(excludeScopes)) return excludeScopes.has(key);
    return Object.prototype.hasOwnProperty.call(excludeScopes, key) && Boolean(excludeScopes[key]);
  };

  let prunedCount = 0;
  const validatedDrafts: Record<string, PersistedScopeDraft> = {};

  for (const [scopeKey, rawEntry] of Object.entries(parsed.drafts)) {
    if (!isValidScopeKey(scopeKey) || isExcluded(scopeKey) || !isPlainRecord(rawEntry)) {
      prunedCount += 1;
      continue;
    }

    const rawUpdatedAt = rawEntry.updatedAt;
    if (
      typeof rawUpdatedAt !== "number" ||
      !Number.isFinite(rawUpdatedAt) ||
      rawUpdatedAt <= 0 ||
      nowMs - rawUpdatedAt > budget.ttlMs
    ) {
      prunedCount += 1;
      continue;
    }

    const updatedAt = normalizeTimestamp(rawUpdatedAt, nowMs);
    const candidate: PersistedScopeDraft = { updatedAt };
    let entryHadInvalidField = updatedAt !== rawUpdatedAt;

    if (rawEntry.text !== undefined) {
      if (typeof rawEntry.text === "string" && rawEntry.text.trim().length > 0) {
        candidate.text = rawEntry.text;
      } else {
        entryHadInvalidField = true;
      }
    }

    if (rawEntry.sideQuestionDraft !== undefined) {
      if (
        typeof rawEntry.sideQuestionDraft === "string" &&
        rawEntry.sideQuestionDraft.trim().length > 0
      ) {
        candidate.sideQuestionDraft = rawEntry.sideQuestionDraft;
      } else {
        entryHadInvalidField = true;
      }
    }

    if (rawEntry.slashDirective !== undefined && rawEntry.slashDirective !== null) {
      if (isComposerInlineDirective(rawEntry.slashDirective)) {
        candidate.slashDirective = rawEntry.slashDirective;
      } else {
        entryHadInvalidField = true;
      }
    }

    const parseSlice = <T>(
      rawVal: unknown,
      normalize: (item: unknown) => T | null,
      assign: (items: T[]) => void,
    ) => {
      if (rawVal === undefined) return;
      const { items, hadInvalid } = collectNormalized(rawVal, normalize);
      if (hadInvalid) entryHadInvalidField = true;
      if (items.length > 0) assign(items);
    };
    parseSlice(
      rawEntry.pastedAttachments,
      (item) => normalizePastedAttachment(item, budget.maxPasteBytes),
      (items) => { candidate.pastedAttachments = items; },
    );
    parseSlice(
      rawEntry.diffQuotes,
      (item) => normalizeDiffQuote(item, budget.maxQuoteCodeBytes),
      (items) => { candidate.diffQuotes = items; },
    );
    parseSlice(
      rawEntry.contextItems,
      (item) => normalizeContextItem(item, budget.maxPasteBytes, budget.maxQuoteCodeBytes),
      (items) => { candidate.contextItems = items; },
    );
    parseSlice(
      rawEntry.inlineMentions,
      (item) => normalizeInlineMention(item, budget.maxPasteBytes),
      (items) => { candidate.inlineMentions = items; },
    );

    const capped = capScopeDraftToBudget(scopeKey, candidate, budget);
    if (!capped) {
      prunedCount += 1;
      continue;
    }
    if (entryHadInvalidField) {
      prunedCount += 1;
    }
    validatedDrafts[scopeKey] = capped;
  }

  const bounded = evictLruToBudget(validatedDrafts, budget.maxTotalBytes);
  prunedCount += bounded.evictedKeys.length;

  const result = emptyHydratedSlices(prunedCount);
  for (const [scopeKey, entry] of Object.entries(bounded.payload.drafts)) {
    result.updatedAtByScope[scopeKey] = entry.updatedAt;
    if (entry.text !== undefined) {
      result.composerDrafts[scopeKey] = entry.text;
    }
    if (entry.pastedAttachments !== undefined) {
      result.pastedAttachments[scopeKey] = entry.pastedAttachments;
    }
    if (entry.diffQuotes !== undefined) {
      result.diffQuotes[scopeKey] = entry.diffQuotes;
    }
    if (entry.contextItems !== undefined) {
      result.contextItems[scopeKey] = entry.contextItems;
    }
    if (entry.inlineMentions !== undefined) {
      result.inlineMentions[scopeKey] = entry.inlineMentions;
    }
    if (entry.slashDirective !== undefined) {
      result.slashDirectives[scopeKey] = entry.slashDirective;
    }
    if (entry.sideQuestionDraft !== undefined) {
      result.sideQuestionDrafts[scopeKey] = entry.sideQuestionDraft;
    }
  }
  return result;
}

function writePayloadWithQuotaFallback(
  storage: StorageLike,
  storageKey: string,
  serialized: SerializedDraftPayload,
): void {
  if (!serialized.json || serialized.keptKeys.length === 0) {
    try {
      storage.removeItem(storageKey);
    } catch {
      // Ignore storage access errors
    }
    return;
  }

  try {
    storage.setItem(storageKey, serialized.json);
    return;
  } catch {
    // Storage quota exceeded or restricted — progressively shed oldest drafts by updatedAt
    const working: Record<string, PersistedScopeDraft> = { ...serialized.payload.drafts };
    const orderedOldestFirst = Object.keys(working).sort((a, b) => {
      const diff = working[a].updatedAt - working[b].updatedAt;
      return diff !== 0 ? diff : a.localeCompare(b);
    });

    while (orderedOldestFirst.length > 1) {
      const dropCount = Math.max(1, Math.ceil(orderedOldestFirst.length / 2));
      for (let i = 0; i < dropCount; i++) {
        const dropKey = orderedOldestFirst.shift();
        if (dropKey) delete working[dropKey];
      }
      if (orderedOldestFirst.length === 0) break;
      try {
        storage.setItem(
          storageKey,
          JSON.stringify({ version: DRAFT_SCHEMA_VERSION, drafts: working }),
        );
        return;
      } catch {
        // Continue shedding
      }
    }

    // Do not call storage.removeItem(storageKey) on quota failure so previously
    // persisted valid drafts survive transient quota errors.
  }
}

function getDefaultStorage(): StorageLike | null {
  if (typeof window === "undefined") return null;
  try {
    return window.localStorage;
  } catch {
    return null;
  }
}

export function createDraftPersistenceController(
  getSnapshot: () => DraftStateSlices,
  options?: DraftPersistenceOptions,
): DraftPersistenceController {
  const storage = options && "storage" in options ? (options.storage ?? null) : getDefaultStorage();
  const storageKey = options?.storageKey ?? DRAFTS_STORAGE_KEY;
  const debounceMs = Math.max(0, options?.debounceMs ?? DRAFT_SAVE_DEBOUNCE_MS);
  const now = options?.now ?? (() => Date.now());
  const budget = resolveBudget(options);
  const windowTarget =
    options && "windowTarget" in options
      ? (options.windowTarget ?? null)
      : typeof window !== "undefined"
        ? window
        : null;
  const documentTarget =
    options && "documentTarget" in options
      ? (options.documentTarget ?? null)
      : typeof document !== "undefined"
        ? document
        : null;

  const updatedAtByScope = new Map<string, number>();
  let debounceTimer: ReturnType<typeof setTimeout> | null = null;
  let dirty = false;
  let disposed = false;

  const clearDebounceTimer = () => {
    if (debounceTimer !== null) {
      clearTimeout(debounceTimer);
      debounceTimer = null;
    }
  };

  const flushNow = (force = false): void => {
    clearDebounceTimer();
    if (disposed || !storage) return;
    if (!dirty && !force) return;
    dirty = false;

    const snapshot = getSnapshot();
    const nowMs = now();
    const serialized = buildSerializedDraftPayload(snapshot, updatedAtByScope, {
      ...budget,
      nowMs,
    });
    writePayloadWithQuotaFallback(storage, storageKey, serialized);
    options?.onPersistPayload?.(serialized.json);

    // Only delete timestamps for scopes that are genuinely empty in memory;
    // preserve timestamps for still-in-memory LRU-evicted scopes to prevent LRU inversion.
    for (const [k, ts] of Array.from(updatedAtByScope.entries())) {
      if (!hasNonEmptyScopeDraft(snapshot, k)) {
        updatedAtByScope.delete(k);
      } else if (ts > nowMs + MAX_FUTURE_TIMESTAMP_SKEW_MS) {
        updatedAtByScope.set(k, nowMs);
      }
    }
  };

  const scheduleDebouncedFlush = (): void => {
    if (disposed || !storage) return;
    clearDebounceTimer();
    debounceTimer = setTimeout(() => {
      debounceTimer = null;
      flushNow();
    }, debounceMs);
  };

  const onUnload = (): void => {
    flushNow();
  };

  const onVisibilityChange = (): void => {
    if (documentTarget?.visibilityState === "hidden") {
      flushNow();
    }
  };

  if (windowTarget) {
    windowTarget.addEventListener("beforeunload", onUnload);
    windowTarget.addEventListener("pagehide", onUnload);
  }
  if (documentTarget) {
    documentTarget.addEventListener("visibilitychange", onVisibilityChange);
  }

  return {
    hydrate(excludeScopes?: ReadonlySet<string> | Record<string, unknown>): HydratedDraftSlices {
      if (!storage) return emptyHydratedSlices(0);
      let raw: string | null = null;
      try {
        raw = storage.getItem(storageKey);
      } catch {
        return emptyHydratedSlices(0);
      }

      const hydrated = parseAndValidatePersistedDrafts(raw, {
        ...budget,
        nowMs: now(),
        excludeScopes,
      });

      updatedAtByScope.clear();
      for (const [scopeKey, ts] of Object.entries(hydrated.updatedAtByScope)) {
        updatedAtByScope.set(scopeKey, ts);
      }

      // Persist cleanup immediately when hydration pruned expired, corrupt, or archived drafts
      if (hydrated.prunedCount > 0 && raw !== null) {
        const cleaned = buildSerializedDraftPayload(hydrated, updatedAtByScope, {
          ...budget,
          nowMs: now(),
        });
        writePayloadWithQuotaFallback(storage, storageKey, cleaned);
        options?.onPersistPayload?.(cleaned.json);
      }

      return hydrated;
    },

    markDirty(scopeKeys: string | Iterable<string>): void {
      if (disposed) return;
      const ts = now();
      let touched = false;
      if (typeof scopeKeys === "string") {
        if (isValidScopeKey(scopeKeys)) {
          updatedAtByScope.set(scopeKeys, ts);
          touched = true;
        }
      } else {
        for (const key of scopeKeys) {
          if (isValidScopeKey(key)) {
            updatedAtByScope.set(key, ts);
            touched = true;
          }
        }
      }
      if (!touched) return;
      dirty = true;
      scheduleDebouncedFlush();
    },

    removeScopes(scopeKeys: Iterable<string>, flushImmediately = true): void {
      if (disposed) return;
      let removedAny = false;
      for (const key of scopeKeys) {
        if (updatedAtByScope.delete(key)) {
          removedAny = true;
        }
      }
      if (!removedAny && !dirty) return;
      dirty = true;
      if (flushImmediately) {
        flushNow();
      } else {
        scheduleDebouncedFlush();
      }
    },

    flushNow,

    exportUpdatedAtByScope(): Record<string, number> {
      const out: Record<string, number> = {};
      for (const [key, ts] of updatedAtByScope.entries()) {
        out[key] = ts;
      }
      return out;
    },

    restoreUpdatedAtByScope(map: Record<string, number>): void {
      const nowMs = now();
      for (const [key, ts] of Object.entries(map)) {
        if (isValidScopeKey(key) && typeof ts === "number" && Number.isFinite(ts) && ts > 0) {
          updatedAtByScope.set(key, normalizeTimestamp(ts, nowMs));
        }
      }
    },

    dispose(): void {
      if (disposed) return;
      disposed = true;
      clearDebounceTimer();
      if (windowTarget) {
        windowTarget.removeEventListener("beforeunload", onUnload);
        windowTarget.removeEventListener("pagehide", onUnload);
      }
      if (documentTarget) {
        documentTarget.removeEventListener("visibilitychange", onVisibilityChange);
      }
    },
  };
}

export interface MergedDraftRecoveryResult {
  composerDrafts?: Record<string, string>;
  pastedAttachments?: Record<string, PersistedPastedAttachment[]>;
  diffQuotes?: Record<string, PersistedDiffQuote[]>;
  contextItems?: Record<string, PersistedContextItem[]>;
  inlineMentions?: Record<string, PersistedInlineMention[]>;
  slashDirectives?: Record<string, ComposerInlineDirective | null>;
  sideQuestionDrafts?: Record<string, string>;
  updatedAtByScope: Record<string, number>;
  recoveredScopes: string[];
}

/**
 * Recover persisted drafts for scopes that are empty in current memory (e.g. cold-start
 * rehydration from Rust SQLite when localStorage lost or evicted recent edits), without
 * overwriting any active user edits already in memory.
 */
export function mergeMissingDraftSlices(
  current: DraftStateSlices,
  fallback: HydratedDraftSlices,
): MergedDraftRecoveryResult | null {
  const recoveredScopes: string[] = [];
  const updatedAtByScope: Record<string, number> = {};
  const out: Partial<Record<keyof DraftStateSlices, Record<string, unknown>>> = {};
  const sliceKeys: readonly (keyof DraftStateSlices)[] = [
    "composerDrafts",
    "pastedAttachments",
    "diffQuotes",
    "contextItems",
    "inlineMentions",
    "slashDirectives",
    "sideQuestionDrafts",
  ];

  for (const [scopeKey, ts] of Object.entries(fallback.updatedAtByScope)) {
    if (!isValidScopeKey(scopeKey) || hasNonEmptyScopeDraft(current, scopeKey)) continue;
    recoveredScopes.push(scopeKey);
    updatedAtByScope[scopeKey] = ts;
    for (const k of sliceKeys) {
      const fbSlice = fallback[k] as Record<string, unknown>;
      if (scopeKey in fbSlice) {
        out[k] ??= { ...((current[k] ?? {}) as Record<string, unknown>) };
        out[k]![scopeKey] = fbSlice[scopeKey];
      }
    }
  }

  if (recoveredScopes.length === 0) return null;
  return {
    ...(out as Partial<MergedDraftRecoveryResult>),
    updatedAtByScope,
    recoveredScopes,
  };
}
