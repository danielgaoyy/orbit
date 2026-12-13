import {
  PersistedContextItemDto,
  PersistedDiffQuoteDto,
  PersistedDraftPayloadV1Dto,
  PersistedInlineMentionDto,
  PersistedPastedAttachmentDto,
  PersistedScopeDraftDto
} from '../OrbitTypes';
import { OrbitComposerDraftBridge } from '../OrbitCoreBridge';
import { orbitLogWarn } from '../OrbitLogger';
import { evictMapByHost, isScopeKeyForHost } from './OrbitStoreCacheEviction';

export const ORBIT_DRAFTS_STORAGE_KEY: string = 'orbit.drafts.v1';
export const ORBIT_DRAFT_SCHEMA_VERSION: number = 1;
export const ORBIT_DRAFT_SAVE_DEBOUNCE_MS: number = 350;
export const ORBIT_DRAFT_TTL_MS: number = 30 * 24 * 60 * 60 * 1000;
export const ORBIT_DRAFT_MAX_TOTAL_BYTES: number = 512 * 1024;
export const ORBIT_DRAFT_MAX_ENTRY_BYTES: number = 128 * 1024;
export const ORBIT_DRAFT_MAX_TEXT_BYTES: number = 64 * 1024;
export const ORBIT_DRAFT_MAX_PASTE_BYTES: number = 64 * 1024;
export const ORBIT_DRAFT_MAX_QUOTE_CODE_BYTES: number = 16 * 1024;
export const ORBIT_DRAFT_MAX_PASTES_PER_SCOPE: number = 16;
export const ORBIT_DRAFT_MAX_QUOTES_PER_SCOPE: number = 32;
export const ORBIT_DRAFT_MAX_CONTEXT_ITEMS_PER_SCOPE: number = 32;
export const ORBIT_DRAFT_MAX_INLINE_MENTIONS_PER_SCOPE: number = 32;

const FORBIDDEN_SCOPE_KEYS: Set<string> = new Set<string>(['__proto__', 'constructor', 'prototype']);

export function composerDraftScopeKey(hostId: string, agentId: string): string {
  const cleanHost = hostId.trim();
  const cleanAgent = agentId.trim();
  if (cleanHost.length === 0) {
    return '';
  }
  if (cleanAgent.length > 0) {
    return `${cleanHost}::${cleanAgent}`;
  }
  return `draft::${cleanHost}`;
}

export function utf8ByteLength(str: string): number {
  if (str.length === 0) {
    return 0;
  }
  let bytes = 0;
  for (let i = 0; i < str.length; ) {
    const cp = str.codePointAt(i) ?? 0;
    if (cp <= 0x7F) {
      bytes += 1;
    } else if (cp <= 0x7FF) {
      bytes += 2;
    } else if (cp <= 0xFFFF) {
      bytes += 3;
    } else {
      bytes += 4;
    }
    i += cp > 0xFFFF ? 2 : 1;
  }
  return bytes;
}

export function truncateUtf8(str: string, maxBytes: number): string {
  if (maxBytes <= 0 || str.length === 0) {
    return '';
  }
  if (str.length * 3 <= maxBytes || utf8ByteLength(str) <= maxBytes) {
    return str;
  }
  let bytes = 0;
  let endIndex = 0;
  for (let i = 0; i < str.length; ) {
    const cp = str.codePointAt(i) ?? 0;
    const step = cp > 0xFFFF ? 2 : 1;
    const cost = cp <= 0x7F ? 1 : (cp <= 0x7FF ? 2 : (cp <= 0xFFFF ? 3 : 4));
    if (bytes + cost > maxBytes) {
      break;
    }
    bytes += cost;
    i += step;
    endIndex = i;
  }
  return str.slice(0, endIndex);
}

function isValidScopeKey(key: string): boolean {
  return key.length > 0 && !FORBIDDEN_SCOPE_KEYS.has(key);
}

interface SanitizeScopeDraftResult {
  draft: PersistedScopeDraftDto | null;
  truncated: boolean;
}

function hasAnyDraftContent(out: PersistedScopeDraftDto): boolean {
  return (
    (out.text !== undefined && out.text.length > 0) ||
    (out.slashDirective !== undefined && out.slashDirective.length > 0) ||
    (out.sideQuestionDraft !== undefined && out.sideQuestionDraft.length > 0) ||
    (out.pastedAttachments !== undefined && out.pastedAttachments.length > 0) ||
    (out.diffQuotes !== undefined && out.diffQuotes.length > 0) ||
    (out.contextItems !== undefined && out.contextItems.length > 0) ||
    (out.inlineMentions !== undefined && out.inlineMentions.length > 0)
  );
}

function snapToCodePointBoundary(str: string, index: number): number {
  let end = Math.max(0, Math.min(index, str.length));
  if (end > 0 && end < str.length) {
    const prev = str.charCodeAt(end - 1);
    const next = str.charCodeAt(end);
    // Avoid splitting a UTF-16 surrogate pair (high 0xD800..0xDBFF + low 0xDC00..0xDFFF).
    if (prev >= 0xD800 && prev <= 0xDBFF && next >= 0xDC00 && next <= 0xDFFF) {
      end -= 1;
    }
  }
  return end;
}

function truncateFieldToMaxJsonBytes(str: string, maxSerializedStringBytes: number): string {
  if (maxSerializedStringBytes <= 2 || str.length === 0) {
    return '';
  }
  if (utf8ByteLength(JSON.stringify(str)) <= maxSerializedStringBytes) {
    return str;
  }
  let low = 0;
  let high = str.length;
  while (low < high) {
    const mid = Math.ceil((low + high) / 2);
    const snapped = snapToCodePointBoundary(str, mid);
    if (snapped <= low) {
      const pairEnd = Math.min(str.length, low + 2);
      if (
        pairEnd <= high &&
        utf8ByteLength(JSON.stringify(str.slice(0, pairEnd))) <= maxSerializedStringBytes
      ) {
        low = pairEnd;
      }
      break;
    }
    if (utf8ByteLength(JSON.stringify(str.slice(0, snapped))) <= maxSerializedStringBytes) {
      low = snapped;
    } else {
      high = snapped - 1;
    }
  }
  const finalEnd = snapToCodePointBoundary(str, low);
  return finalEnd > 0 ? str.slice(0, finalEnd) : '';
}

function sanitizeScopeDraftWithMeta(
  draft: PersistedScopeDraftDto,
  nowMs: number
): SanitizeScopeDraftResult {
  const updatedAt = Number.isFinite(draft.updatedAt) && draft.updatedAt > 0
    ? Math.floor(draft.updatedAt)
    : nowMs;
  if (nowMs - updatedAt > ORBIT_DRAFT_TTL_MS) {
    return { draft: null, truncated: false };
  }

  const out: PersistedScopeDraftDto = {
    updatedAt: updatedAt
  };
  let hasContent = false;
  let truncated = false;

  if (draft.text !== undefined && draft.text.length > 0) {
    out.text = truncateUtf8(draft.text, ORBIT_DRAFT_MAX_TEXT_BYTES);
    if (out.text.length < draft.text.length) {
      truncated = true;
    }
    if (out.text.length > 0) {
      hasContent = true;
    }
  }

  if (draft.slashDirective !== undefined && draft.slashDirective.trim().length > 0) {
    const trimmedSlash = draft.slashDirective.trim();
    out.slashDirective = truncateUtf8(trimmedSlash, 128);
    if (out.slashDirective.length < trimmedSlash.length) {
      truncated = true;
    }
    hasContent = true;
  }

  if (draft.sideQuestionDraft !== undefined && draft.sideQuestionDraft.length > 0) {
    out.sideQuestionDraft = truncateUtf8(draft.sideQuestionDraft, ORBIT_DRAFT_MAX_TEXT_BYTES);
    if (out.sideQuestionDraft.length < draft.sideQuestionDraft.length) {
      truncated = true;
    }
    if (out.sideQuestionDraft.length > 0) {
      hasContent = true;
    }
  }

  if (draft.pastedAttachments !== undefined && draft.pastedAttachments.length > 0) {
    const pastes: PersistedPastedAttachmentDto[] = [];
    for (
      let i = 0;
      i < draft.pastedAttachments.length && pastes.length < ORBIT_DRAFT_MAX_PASTES_PER_SCOPE;
      i++
    ) {
      const p = draft.pastedAttachments[i];
      if (
        p.id.length > 0 &&
        p.content.length > 0 &&
        utf8ByteLength(p.content) <= ORBIT_DRAFT_MAX_PASTE_BYTES
      ) {
        const cleanPaste: PersistedPastedAttachmentDto = {
          id: truncateUtf8(p.id, 128),
          label: truncateUtf8(p.label, 512),
          lineCount: p.lineCount >= 1 ? Math.floor(p.lineCount) : p.content.split('\n').length,
          content: p.content
        };
        if (p.filename !== undefined && p.filename.length > 0) {
          cleanPaste.filename = truncateUtf8(p.filename, 512);
        }
        pastes.push(cleanPaste);
      }
    }
    if (pastes.length > 0) {
      out.pastedAttachments = pastes;
      hasContent = true;
    }
  }

  if (draft.diffQuotes !== undefined && draft.diffQuotes.length > 0) {
    const quotes: PersistedDiffQuoteDto[] = [];
    for (
      let i = 0;
      i < draft.diffQuotes.length && quotes.length < ORBIT_DRAFT_MAX_QUOTES_PER_SCOPE;
      i++
    ) {
      const q = draft.diffQuotes[i];
      if (q.id.length > 0 && q.path.length > 0) {
        quotes.push({
          id: truncateUtf8(q.id, 128),
          path: truncateUtf8(q.path, 1024),
          lineNumber: q.lineNumber !== null && Number.isFinite(q.lineNumber)
            ? Math.floor(q.lineNumber)
            : null,
          code: truncateUtf8(q.code, ORBIT_DRAFT_MAX_QUOTE_CODE_BYTES)
        });
      }
    }
    if (quotes.length > 0) {
      out.diffQuotes = quotes;
      hasContent = true;
    }
  }

  if (draft.contextItems !== undefined && draft.contextItems.length > 0) {
    const ctxs: PersistedContextItemDto[] = [];
    for (
      let i = 0;
      i < draft.contextItems.length && ctxs.length < ORBIT_DRAFT_MAX_CONTEXT_ITEMS_PER_SCOPE;
      i++
    ) {
      const c = draft.contextItems[i];
      if (c.id.length > 0 && c.kind.length > 0) {
        if (
          c.kind === 'terminal_output' &&
          c.content !== undefined &&
          utf8ByteLength(c.content) > ORBIT_DRAFT_MAX_PASTE_BYTES
        ) {
          continue;
        }
        ctxs.push(c);
      }
    }
    if (ctxs.length > 0) {
      out.contextItems = ctxs;
      hasContent = true;
    }
  }

  if (draft.inlineMentions !== undefined && draft.inlineMentions.length > 0) {
    const mentions: PersistedInlineMentionDto[] = [];
    for (
      let i = 0;
      i < draft.inlineMentions.length && mentions.length < ORBIT_DRAFT_MAX_INLINE_MENTIONS_PER_SCOPE;
      i++
    ) {
      const m = draft.inlineMentions[i];
      if (m.token.length > 0 && m.kind.length > 0) {
        if (
          m.kind === 'terminal_output' &&
          m.content !== undefined &&
          utf8ByteLength(m.content) > ORBIT_DRAFT_MAX_PASTE_BYTES
        ) {
          continue;
        }
        mentions.push(m);
      }
    }
    if (mentions.length > 0) {
      out.inlineMentions = mentions;
      hasContent = true;
    }
  }

  if (!hasContent) {
    return { draft: null, truncated: truncated };
  }

  // Enforce per-entry 128 KB budget by dropping lowest-priority blobs first, then progressively
  // truncating `sideQuestionDraft` and `text` on valid UTF-8 / surrogate-pair boundaries (P1-35)
  // instead of wiping the entire draft.
  let entryBytes = utf8ByteLength(JSON.stringify(out));
  if (entryBytes <= ORBIT_DRAFT_MAX_ENTRY_BYTES) {
    return { draft: out, truncated: truncated };
  }
  if (out.pastedAttachments !== undefined) {
    out.pastedAttachments = undefined;
    truncated = true;
    entryBytes = utf8ByteLength(JSON.stringify(out));
    if (entryBytes <= ORBIT_DRAFT_MAX_ENTRY_BYTES) {
      return { draft: hasAnyDraftContent(out) ? out : null, truncated: true };
    }
  }
  if (out.contextItems !== undefined) {
    out.contextItems = undefined;
    truncated = true;
    entryBytes = utf8ByteLength(JSON.stringify(out));
    if (entryBytes <= ORBIT_DRAFT_MAX_ENTRY_BYTES) {
      return { draft: hasAnyDraftContent(out) ? out : null, truncated: true };
    }
  }
  if (out.diffQuotes !== undefined) {
    out.diffQuotes = undefined;
    truncated = true;
    entryBytes = utf8ByteLength(JSON.stringify(out));
    if (entryBytes <= ORBIT_DRAFT_MAX_ENTRY_BYTES) {
      return { draft: hasAnyDraftContent(out) ? out : null, truncated: true };
    }
  }
  if (out.inlineMentions !== undefined) {
    out.inlineMentions = undefined;
    truncated = true;
    entryBytes = utf8ByteLength(JSON.stringify(out));
    if (entryBytes <= ORBIT_DRAFT_MAX_ENTRY_BYTES) {
      return { draft: hasAnyDraftContent(out) ? out : null, truncated: true };
    }
  }
  if (out.sideQuestionDraft !== undefined && out.sideQuestionDraft.length > 0) {
    const origSide = out.sideQuestionDraft;
    out.sideQuestionDraft = undefined;
    const baseWithoutSideBytes = utf8ByteLength(JSON.stringify(out));
    const sideKeyOverheadBytes = 21; // `,"sideQuestionDraft":`
    const availSideJsonBytes = ORBIT_DRAFT_MAX_ENTRY_BYTES - baseWithoutSideBytes - sideKeyOverheadBytes;
    if (availSideJsonBytes > 2) {
      const trimmedSide = truncateFieldToMaxJsonBytes(origSide, availSideJsonBytes);
      if (trimmedSide.length > 0) {
        out.sideQuestionDraft = trimmedSide;
      }
    }
    truncated = true;
    entryBytes = utf8ByteLength(JSON.stringify(out));
    if (entryBytes <= ORBIT_DRAFT_MAX_ENTRY_BYTES) {
      return { draft: hasAnyDraftContent(out) ? out : null, truncated: true };
    }
  }
  if (out.text !== undefined && out.text.length > 0) {
    const origText = out.text;
    out.text = undefined;
    const baseWithoutTextBytes = utf8ByteLength(JSON.stringify(out));
    const textKeyOverheadBytes = 8; // `,"text":`
    const availTextJsonBytes = ORBIT_DRAFT_MAX_ENTRY_BYTES - baseWithoutTextBytes - textKeyOverheadBytes;
    if (availTextJsonBytes > 2) {
      const trimmedText = truncateFieldToMaxJsonBytes(origText, availTextJsonBytes);
      if (trimmedText.length > 0) {
        out.text = trimmedText;
      }
    }
    truncated = true;
    entryBytes = utf8ByteLength(JSON.stringify(out));
    if (entryBytes <= ORBIT_DRAFT_MAX_ENTRY_BYTES) {
      return { draft: hasAnyDraftContent(out) ? out : null, truncated: true };
    }
  }
  return { draft: null, truncated: true };
}

interface ScopeSortEntry {
  key: string;
  updatedAt: number;
  draft: PersistedScopeDraftDto;
}

export interface OrbitComposerToastSink {
  onDraftToast(message: string, isError: boolean): void;
  onDraftTruncated?(): void;
}

/**
 * Per-session SQLite-persisted composer draft store using the desktop-compatible
 * single storage key `orbit.drafts.v1` (`version: 1`).
 */
@ObservedV2
export class OrbitComposerStore {
  @Trace public activeScopeKey: string = '';
  @Trace public text: string = '';
  @Trace public slashDirective: string = '';
  @Trace public sideQuestionDraft: string = '';
  @Trace public pastedAttachments: PersistedPastedAttachmentDto[] = [];
  @Trace public diffQuotes: PersistedDiffQuoteDto[] = [];
  @Trace public contextItems: PersistedContextItemDto[] = [];
  @Trace public inlineMentions: PersistedInlineMentionDto[] = [];

  // Non-@Trace backing map of all persisted scope drafts.
  private readonly draftsByScope: Map<string, PersistedScopeDraftDto> =
    new Map<string, PersistedScopeDraftDto>();

  private bridge: OrbitComposerDraftBridge | null = null;
  private toastSink: OrbitComposerToastSink | null = null;
  private debounceTimerId: number = -1;
  private dirty: boolean = false;
  private activeScopeDirty: boolean = false;
  private hydrated: boolean = false;
  private writeErrorToasted: boolean = false;
  private truncatedNotifiedForActive: boolean = false;
  /** Set `true` when the latest `sanitizeScopeDraft` call dropped blobs or truncated text to stay under 128 KB. */
  public lastSanitizeTruncated: boolean = false;

  public consumeLastSanitizeTruncated(): boolean {
    const val = this.lastSanitizeTruncated;
    this.lastSanitizeTruncated = false;
    return val;
  }

  public bindBridge(bridge: OrbitComposerDraftBridge | null): void {
    this.bridge = bridge;
  }

  public setToastSink(sink: OrbitComposerToastSink | null): void {
    this.toastSink = sink;
  }

  public hydrate(nowMs: number = Date.now()): void {
    this.draftsByScope.clear();
    this.activeScopeDirty = false;
    this.hydrated = true;
    if (this.bridge === null) {
      return;
    }
    try {
      const raw = this.bridge.getComposerDraftJson(ORBIT_DRAFTS_STORAGE_KEY);
      if (raw === null || raw.trim().length === 0) {
        if (this.activeScopeKey.length > 0) {
          this.loadScopeIntoMemory(this.activeScopeKey);
        }
        return;
      }
      const parsed = JSON.parse(raw) as PersistedDraftPayloadV1Dto;
      if (
        parsed === null ||
        typeof parsed !== 'object' ||
        parsed.version !== ORBIT_DRAFT_SCHEMA_VERSION ||
        parsed.drafts === null ||
        parsed.drafts === undefined ||
        typeof parsed.drafts !== 'object' ||
        Array.isArray(parsed.drafts)
      ) {
        orbitLogWarn('OrbitComposerStore', 'Invalid orbit.drafts.v1 payload; discarding', raw.length);
        return;
      }
      let anyHydrateTruncated = false;
      const keys = Object.keys(parsed.drafts);
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        if (!isValidScopeKey(k)) {
          continue;
        }
        const entry = parsed.drafts[k];
        if (entry === undefined || entry === null || typeof entry !== 'object') {
          continue;
        }
        const res = sanitizeScopeDraftWithMeta(entry, nowMs);
        if (res.truncated) {
          anyHydrateTruncated = true;
        }
        if (res.draft !== null) {
          this.draftsByScope.set(k, res.draft);
        }
      }
      this.lastSanitizeTruncated = anyHydrateTruncated;
      if (this.activeScopeKey.length > 0) {
        this.loadScopeIntoMemory(this.activeScopeKey);
      }
    } catch (err) {
      orbitLogWarn('OrbitComposerStore', 'Corrupt orbit.drafts.v1 JSON; discarding payload', err as Object);
      this.draftsByScope.clear();
    }
  }

  public setActiveScope(hostId: string, agentId: string, nowMs: number = Date.now()): void {
    const nextScope = composerDraftScopeKey(hostId, agentId);
    if (nextScope === this.activeScopeKey) {
      return;
    }
    if (this.activeScopeKey.length > 0) {
      if (this.activeScopeDirty) {
        this.syncActiveScopeIntoMap(nowMs);
      }
      if (this.dirty) {
        this.flushNow(nowMs);
      }
    }
    this.activeScopeKey = nextScope;
    this.activeScopeDirty = false;
    this.truncatedNotifiedForActive = false;
    if (nextScope.length > 0) {
      this.loadScopeIntoMemory(nextScope);
    } else {
      this.resetInMemoryFields();
    }
  }

  public remapScope(
    oldHostId: string,
    oldAgentId: string,
    newHostId: string,
    newAgentId: string,
    nowMs: number = Date.now()
  ): void {
    const oldKey = composerDraftScopeKey(oldHostId, oldAgentId);
    const newKey = composerDraftScopeKey(newHostId, newAgentId);
    if (oldKey.length === 0 || newKey.length === 0 || oldKey === newKey) {
      return;
    }
    const cleanNowMs = Number.isFinite(nowMs) && nowMs > 0 ? Math.floor(nowMs) : Math.floor(Date.now());
    if (this.activeScopeKey === oldKey) {
      if (this.activeScopeDirty) {
        this.syncActiveScopeIntoMap(cleanNowMs);
      }
      const moved = this.draftsByScope.get(oldKey);
      this.draftsByScope.delete(oldKey);
      if (moved !== undefined) {
        moved.updatedAt = cleanNowMs;
        this.draftsByScope.set(newKey, moved);
      }
      this.activeScopeKey = newKey;
      this.activeScopeDirty = false;
      if (moved !== undefined || this.dirty) {
        this.dirty = true;
        this.flushNow(cleanNowMs);
      }
      return;
    }
    const existing = this.draftsByScope.get(oldKey);
    if (existing !== undefined) {
      this.draftsByScope.delete(oldKey);
      existing.updatedAt = cleanNowMs;
      this.draftsByScope.set(newKey, existing);
      this.dirty = true;
      this.flushNow(cleanNowMs);
    }
  }

  public setText(nextText: string): void {
    if (this.text === nextText) {
      return;
    }
    this.text = nextText;
    this.markDirtyAndSchedule();
  }

  /**
   * Apply a remote-synced draft text update for `scopeKey` without triggering outbound echo.
   * For background scopes, updates only the backing map (zero `@Trace` UI re-render on active Composer).
   */
  public applyRemoteTextForScope(scopeKey: string, nextText: string, nowMs: number = Date.now()): void {
    if (!isValidScopeKey(scopeKey)) {
      return;
    }
    if (scopeKey === this.activeScopeKey) {
      if (this.text === nextText) {
        return;
      }
      this.text = nextText;
      this.markDirtyAndSchedule();
      return;
    }
    const existing = this.draftsByScope.get(scopeKey);
    if (existing !== undefined) {
      if ((existing.text ?? '') === nextText) {
        return;
      }
      const updated: PersistedScopeDraftDto = {
        text: nextText.length > 0 ? nextText : undefined,
        slashDirective: existing.slashDirective,
        sideQuestionDraft: existing.sideQuestionDraft,
        pastedAttachments: existing.pastedAttachments,
        diffQuotes: existing.diffQuotes,
        contextItems: existing.contextItems,
        inlineMentions: existing.inlineMentions,
        updatedAt: nowMs
      };
      const res = sanitizeScopeDraftWithMeta(updated, nowMs);
      this.lastSanitizeTruncated = res.truncated;
      if (res.draft !== null) {
        this.draftsByScope.set(scopeKey, res.draft);
      } else {
        this.draftsByScope.delete(scopeKey);
      }
      this.dirty = true;
      this.scheduleDebouncedFlush();
    } else if (nextText.length > 0) {
      const res = sanitizeScopeDraftWithMeta({ text: nextText, updatedAt: nowMs }, nowMs);
      this.lastSanitizeTruncated = res.truncated;
      if (res.draft !== null) {
        this.draftsByScope.set(scopeKey, res.draft);
        this.dirty = true;
        this.scheduleDebouncedFlush();
      }
    }
  }

  public setSlashDirective(nextDirective: string): void {
    const clean = nextDirective.trim();
    if (this.slashDirective === clean) {
      return;
    }
    this.slashDirective = clean;
    this.markDirtyAndSchedule();
  }

  public setSideQuestionDraft(nextDraft: string): void {
    if (this.sideQuestionDraft === nextDraft) {
      return;
    }
    this.sideQuestionDraft = nextDraft;
    this.markDirtyAndSchedule();
  }

  public setPastedAttachments(items: PersistedPastedAttachmentDto[]): void {
    if (items.length === 0 && this.pastedAttachments.length === 0) {
      return;
    }
    this.pastedAttachments = items;
    this.markDirtyAndSchedule();
  }

  public setDiffQuotes(items: PersistedDiffQuoteDto[]): void {
    if (items.length === 0 && this.diffQuotes.length === 0) {
      return;
    }
    this.diffQuotes = items;
    this.markDirtyAndSchedule();
  }

  public setContextItems(items: PersistedContextItemDto[]): void {
    if (items.length === 0 && this.contextItems.length === 0) {
      return;
    }
    this.contextItems = items;
    this.markDirtyAndSchedule();
  }

  public setInlineMentions(items: PersistedInlineMentionDto[]): void {
    if (items.length === 0 && this.inlineMentions.length === 0) {
      return;
    }
    this.inlineMentions = items;
    this.markDirtyAndSchedule();
  }

  public clearActiveDraft(flushImmediately: boolean = true, nowMs: number = Date.now()): void {
    this.truncatedNotifiedForActive = false;
    const hadInMemory =
      this.text.length > 0 ||
      this.slashDirective.length > 0 ||
      this.sideQuestionDraft.length > 0 ||
      this.pastedAttachments.length > 0 ||
      this.diffQuotes.length > 0 ||
      this.contextItems.length > 0 ||
      this.inlineMentions.length > 0;
    const hadInMap = this.activeScopeKey.length > 0 && this.draftsByScope.has(this.activeScopeKey);
    this.activeScopeDirty = false;
    if (!hadInMemory && !hadInMap) {
      if (flushImmediately && this.dirty) {
        this.flushNow(nowMs);
      }
      return;
    }
    this.resetInMemoryFields();
    if (hadInMap) {
      this.draftsByScope.delete(this.activeScopeKey);
    }
    this.dirty = true;
    if (flushImmediately) {
      this.flushNow(nowMs);
    } else {
      this.scheduleDebouncedFlush();
    }
  }

  /**
   * Unconditionally merges text (and optional slash directive) into a specific `(hostId, agentId)`
   * draft scope — even when the user has already switched to another session — so queued-prompt
   * edit handoff (R4-07) and failed idle-send restoration (R4-09) NEVER drop text or overwrite
   * text newly typed in the origin scope.
   */
  public mergeTextIntoScope(
    hostId: string,
    agentId: string,
    textToMerge: string,
    prepend: boolean,
    slashDirective: string = '',
    nowMs: number = Date.now()
  ): void {
    const scopeKey = composerDraftScopeKey(hostId, agentId);
    if (!isValidScopeKey(scopeKey)) {
      return;
    }
    const cleanSlash = slashDirective.trim();
    if (scopeKey === this.activeScopeKey) {
      let mutated = false;
      if (textToMerge.length > 0) {
        if (this.text.trim().length > 0) {
          this.text = prepend ? `${textToMerge}\n${this.text}` : `${this.text}\n${textToMerge}`;
        } else {
          this.text = textToMerge;
        }
        mutated = true;
      }
      if (cleanSlash.length > 0 && this.slashDirective.trim().length === 0) {
        this.slashDirective = cleanSlash;
        mutated = true;
      }
      if (mutated || this.dirty || this.activeScopeDirty) {
        this.dirty = true;
        this.activeScopeDirty = true;
        this.flushNow(nowMs);
      }
      return;
    }
    const existing = this.draftsByScope.get(scopeKey);
    const prevText = existing?.text ?? '';
    let nextText = prevText;
    if (textToMerge.length > 0) {
      if (prevText.trim().length > 0) {
        nextText = prepend ? `${textToMerge}\n${prevText}` : `${prevText}\n${textToMerge}`;
      } else {
        nextText = textToMerge;
      }
    }
    const prevSlash = existing?.slashDirective ?? '';
    const nextSlash = prevSlash.trim().length > 0 ? prevSlash : cleanSlash;
    const candidate: PersistedScopeDraftDto = {
      updatedAt: nowMs,
      text: nextText.length > 0 ? nextText : undefined,
      slashDirective: nextSlash.length > 0 ? nextSlash : undefined,
      sideQuestionDraft: existing?.sideQuestionDraft,
      pastedAttachments: existing?.pastedAttachments,
      diffQuotes: existing?.diffQuotes,
      contextItems: existing?.contextItems,
      inlineMentions: existing?.inlineMentions
    };
    const res = sanitizeScopeDraftWithMeta(candidate, nowMs);
    this.lastSanitizeTruncated = res.truncated;
    if (res.draft !== null) {
      this.draftsByScope.set(scopeKey, res.draft);
      this.dirty = true;
      this.flushNow(nowMs);
    }
  }

  public getDraftForScope(scopeKey: string): PersistedScopeDraftDto | null {
    if (scopeKey === this.activeScopeKey && this.activeScopeDirty) {
      this.syncActiveScopeIntoMap(Date.now());
    }
    const found = this.draftsByScope.get(scopeKey);
    return found !== undefined ? found : null;
  }

  public isHydrated(): boolean {
    return this.hydrated;
  }

  public flushNow(nowMs: number = Date.now()): boolean {
    this.cancelDebounceTimer();
    if (!this.dirty || this.bridge === null) {
      return true;
    }
    if (this.activeScopeKey.length > 0 && this.activeScopeDirty) {
      this.syncActiveScopeIntoMap(nowMs);
    }

    // All entries in draftsByScope were already sanitized on hydrate/write; only enforce TTL here.
    const sortedEntries: ScopeSortEntry[] = [];
    this.draftsByScope.forEach((draft: PersistedScopeDraftDto, scopeKey: string): void => {
      if (!isValidScopeKey(scopeKey)) {
        return;
      }
      if (nowMs - draft.updatedAt > ORBIT_DRAFT_TTL_MS) {
        return;
      }
      sortedEntries.push({
        key: scopeKey,
        updatedAt: draft.updatedAt,
        draft: draft
      });
    });

    // Sort newest first (keep active scope highest priority on tie / eviction).
    sortedEntries.sort((a: ScopeSortEntry, b: ScopeSortEntry): number => {
      if (a.key === this.activeScopeKey && b.key !== this.activeScopeKey) {
        return -1;
      }
      if (b.key === this.activeScopeKey && a.key !== this.activeScopeKey) {
        return 1;
      }
      return b.updatedAt - a.updatedAt;
    });

    // Accumulate exact UTF-8 byte length incrementally in O(N) using single-pass per-entry fragments.
    const payloadPrefix = `{"version":${ORBIT_DRAFT_SCHEMA_VERSION},"drafts":{`;
    const payloadSuffix = '}}';
    let totalBytes = utf8ByteLength(payloadPrefix) + utf8ByteLength(payloadSuffix);
    const keptList: ScopeSortEntry[] = [];
    const keptFragments: string[] = [];
    let evictedAny = false;
    for (let i = 0; i < sortedEntries.length; i++) {
      const entry = sortedEntries[i];
      const fragment = `${JSON.stringify(entry.key)}:${JSON.stringify(entry.draft)}`;
      const fragmentBytes = utf8ByteLength(fragment);
      const commaBytes = keptFragments.length > 0 ? 1 : 0;
      if (totalBytes + commaBytes + fragmentBytes > ORBIT_DRAFT_MAX_TOTAL_BYTES) {
        evictedAny = true;
        continue;
      }
      totalBytes += commaBytes + fragmentBytes;
      keptList.push(entry);
      keptFragments.push(fragment);
    }

    this.draftsByScope.clear();
    for (let i = 0; i < keptList.length; i++) {
      const item = keptList[i];
      this.draftsByScope.set(item.key, item.draft);
    }

    try {
      if (keptList.length === 0) {
        this.bridge.deleteComposerDraft(ORBIT_DRAFTS_STORAGE_KEY);
      } else {
        if (totalBytes > ORBIT_DRAFT_MAX_TOTAL_BYTES) {
          this.notifyWriteFailureOnce('Draft exceeds 512 KB storage limit');
          return false;
        }
        const serialized = `${payloadPrefix}${keptFragments.join(',')}${payloadSuffix}`;
        this.bridge.setComposerDraft(ORBIT_DRAFTS_STORAGE_KEY, serialized);
      }
      this.dirty = false;
      this.writeErrorToasted = false;
      if (evictedAny) {
        orbitLogWarn('OrbitComposerStore', 'Evicted oldest drafts to stay within 512 KB budget');
      }
      return true;
    } catch (err) {
      orbitLogWarn('OrbitComposerStore', 'Failed to persist composer draft to SQLite', err as Object);
      this.notifyWriteFailureOnce('Failed to save composer draft');
      return false;
    }
  }

  /**
   * Evicts all composer drafts belonging to a removed host and flushes SQLite persistence.
   */
  public evictHost(hostId: string): number {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return 0;
    }
    const evicted = evictMapByHost(this.draftsByScope, cleanHost);
    let activeCleared = false;
    if (isScopeKeyForHost(this.activeScopeKey, cleanHost)) {
      this.activeScopeKey = '';
      this.activeScopeDirty = false;
      this.truncatedNotifiedForActive = false;
      this.resetInMemoryFields();
      activeCleared = true;
    }
    if (evicted > 0 || activeCleared) {
      this.dirty = true;
      this.flushNow();
    }
    return evicted + (activeCleared ? 1 : 0);
  }

  public dispose(): void {
    this.flushNow();
    this.cancelDebounceTimer();
  }

  private markDirtyAndSchedule(): void {
    this.dirty = true;
    if (this.activeScopeKey.length > 0) {
      this.activeScopeDirty = true;
    }
    this.scheduleDebouncedFlush();
  }

  private scheduleDebouncedFlush(): void {
    this.cancelDebounceTimer();
    this.debounceTimerId = setTimeout((): void => {
      this.debounceTimerId = -1;
      this.flushNow();
    }, ORBIT_DRAFT_SAVE_DEBOUNCE_MS);
  }

  private cancelDebounceTimer(): void {
    if (this.debounceTimerId !== -1) {
      clearTimeout(this.debounceTimerId);
      this.debounceTimerId = -1;
    }
  }

  private resetInMemoryFields(): void {
    if (this.text.length > 0) {
      this.text = '';
    }
    if (this.slashDirective.length > 0) {
      this.slashDirective = '';
    }
    if (this.sideQuestionDraft.length > 0) {
      this.sideQuestionDraft = '';
    }
    if (this.pastedAttachments.length > 0) {
      this.pastedAttachments = [];
    }
    if (this.diffQuotes.length > 0) {
      this.diffQuotes = [];
    }
    if (this.contextItems.length > 0) {
      this.contextItems = [];
    }
    if (this.inlineMentions.length > 0) {
      this.inlineMentions = [];
    }
  }

  private loadScopeIntoMemory(scopeKey: string): void {
    const saved = this.draftsByScope.get(scopeKey);
    if (saved === undefined) {
      this.resetInMemoryFields();
      return;
    }
    this.text = saved.text ?? '';
    this.slashDirective = saved.slashDirective ?? '';
    this.sideQuestionDraft = saved.sideQuestionDraft ?? '';
    if (saved.pastedAttachments !== undefined && saved.pastedAttachments.length > 0) {
      this.pastedAttachments = saved.pastedAttachments.slice();
    } else if (this.pastedAttachments.length > 0) {
      this.pastedAttachments = [];
    }
    if (saved.diffQuotes !== undefined && saved.diffQuotes.length > 0) {
      this.diffQuotes = saved.diffQuotes.slice();
    } else if (this.diffQuotes.length > 0) {
      this.diffQuotes = [];
    }
    if (saved.contextItems !== undefined && saved.contextItems.length > 0) {
      this.contextItems = saved.contextItems.slice();
    } else if (this.contextItems.length > 0) {
      this.contextItems = [];
    }
    if (saved.inlineMentions !== undefined && saved.inlineMentions.length > 0) {
      this.inlineMentions = saved.inlineMentions.slice();
    } else if (this.inlineMentions.length > 0) {
      this.inlineMentions = [];
    }
  }

  private syncActiveScopeIntoMap(nowMs: number): void {
    this.activeScopeDirty = false;
    if (!isValidScopeKey(this.activeScopeKey)) {
      return;
    }
    const candidate: PersistedScopeDraftDto = {
      updatedAt: nowMs,
      text: this.text.length > 0 ? this.text : undefined,
      slashDirective: this.slashDirective.length > 0 ? this.slashDirective : undefined,
      sideQuestionDraft: this.sideQuestionDraft.length > 0 ? this.sideQuestionDraft : undefined,
      pastedAttachments: this.pastedAttachments.length > 0 ? this.pastedAttachments.slice() : undefined,
      diffQuotes: this.diffQuotes.length > 0 ? this.diffQuotes.slice() : undefined,
      contextItems: this.contextItems.length > 0 ? this.contextItems.slice() : undefined,
      inlineMentions: this.inlineMentions.length > 0 ? this.inlineMentions.slice() : undefined
    };
    const res = sanitizeScopeDraftWithMeta(candidate, nowMs);
    this.lastSanitizeTruncated = res.truncated;
    if (res.truncated) {
      this.notifyDraftTruncatedOnce();
    } else {
      this.truncatedNotifiedForActive = false;
    }
    if (res.draft === null) {
      if (this.draftsByScope.has(this.activeScopeKey)) {
        this.draftsByScope.delete(this.activeScopeKey);
        this.dirty = true;
      }
    } else {
      this.draftsByScope.set(this.activeScopeKey, res.draft);
    }
  }

  private notifyDraftTruncatedOnce(): void {
    if (this.truncatedNotifiedForActive) {
      return;
    }
    this.truncatedNotifiedForActive = true;
    if (this.toastSink !== null && this.toastSink.onDraftTruncated !== undefined) {
      this.toastSink.onDraftTruncated();
    }
  }

  private notifyWriteFailureOnce(message: string): void {
    if (this.writeErrorToasted) {
      return;
    }
    this.writeErrorToasted = true;
    if (this.toastSink !== null) {
      this.toastSink.onDraftToast(message, true);
    }
  }
}
