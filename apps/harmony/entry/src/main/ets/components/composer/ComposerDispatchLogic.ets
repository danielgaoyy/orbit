export type ActiveTurnSendBehavior = 'queue' | 'steer';

export type ComposerRightActionKind =
  | 'voice_stop'
  | 'stop'
  | 'send_busy'
  | 'send_idle'
  | 'voice_idle';

/**
 * Resolves the single stationary circular right-hand action button in `OmniComposer`.
 * Parity contract with Desktop `resolveComposerActionMode`:
 * - Voice recording always takes precedence (`voice_stop`).
 * - While the active agent is busy (running or awaiting permission):
 *   - Non-empty draft or attachments -> single circular `↑` Send (`send_busy`; long-press opens delivery & stop-only menu).
 *   - Empty draft -> single circular danger-red square `■` Stop (`stop`).
 * - While idle:
 *   - Non-empty draft or attachments -> single circular `↑` Send (`send_idle`).
 *   - Empty draft -> circular voice dictation mic (`voice_idle`).
 */
export function resolveHarmonyComposerRightAction(
  isVoiceRecording: boolean,
  isAgentBusy: boolean,
  canSend: boolean
): ComposerRightActionKind {
  if (isVoiceRecording) {
    return 'voice_stop';
  }
  if (isAgentBusy) {
    return canSend ? 'send_busy' : 'stop';
  }
  return canSend ? 'send_idle' : 'voice_idle';
}

export type PromptDispatchMode =
  | 'send_idle'
  | 'steer'
  | 'enqueue_server'
  | 'enqueue_local';

export interface ResolvePromptDispatchInput {
  hasActiveAgent: boolean;
  isRunning: boolean;
  statusState: string;
  statusLabel?: string;
  isAwaitingPermission: boolean;
  hasPendingPermissions: boolean;
  hasPendingQuestions: boolean;
  hasBackgroundTasks?: boolean | null;
  hasArmedTimers?: boolean;
  supportsServerQueue: boolean;
  wantsSteer: boolean;
  isVoice?: boolean;
}

function isLegacyTimerWaitingLabel(lbl: string): boolean {
  return /^waiting\b.*\btimers?\b/i.test(lbl);
}

function isLegacyAnyWaitingLabel(lbl: string): boolean {
  return (
    /^waiting\b/i.test(lbl) ||
    /^running\s*\(.*background task/i.test(lbl) ||
    /^background task$/i.test(lbl)
  );
}

/**
 * Exact HarmonyOS port of desktop `isAgentBackgroundWaiting`
 * (`apps/desktop/src/lib/agent-status.ts`).
 * Includes the legacy `status_label` fallback for older daemons that omit `has_background_tasks`.
 */
export function isAgentBackgroundWaiting(
  hasBackgroundTasks: boolean | null | undefined,
  statusLabel?: string
): boolean {
  if (typeof hasBackgroundTasks === 'boolean') {
    return hasBackgroundTasks;
  }
  const lbl = (statusLabel ?? '').trim();
  if (lbl.length === 0) {
    return false;
  }
  return isLegacyAnyWaitingLabel(lbl) && !isLegacyTimerWaitingLabel(lbl);
}

/**
 * Exact HarmonyOS port of desktop `isAgentForegroundRunning`
 * (`apps/desktop/src/lib/agent-status.ts`).
 */
export function isAgentForegroundRunning(
  isRunning: boolean,
  hasBackgroundTasks: boolean | null | undefined,
  statusLabel?: string
): boolean {
  if (!isRunning) {
    return false;
  }
  if (isAgentBackgroundWaiting(hasBackgroundTasks, statusLabel)) {
    return false;
  }
  return !isLegacyAnyWaitingLabel((statusLabel ?? '').trim());
}

/**
 * Exact HarmonyOS port of desktop `resolvePromptDispatchMode`
 * (`apps/desktop/src/lib/orbit-ipc.ts:1578-1598`) with unified voice queueing semantics:
 *
 * Invariants:
 * - New session drafts (`!hasActiveAgent`) dispatch via `send_idle` (creates the session).
 * - Waiting on permission or question ALWAYS enqueues (never steers or interrupts),
 *   even when `wantsSteer` or `wantsInterrupt` is true.
 * - Voice dictation on ANY existing active agent ALWAYS routes through the queue pipeline
 *   (`enqueue_server` / `enqueue_local`) regardless of running / awaiting / idle state
 *   (so it never steers/interrupts an active turn, never cancels a pending gate, and on
 *   idle agents drains cleanly through the server/local queue without TOCTOU races).
 * - Non-voice background-waiting agents (`isAgentBackgroundWaiting === true`) are NOT
 *   foreground-busy and dispatch directly as `send_idle`.
 */
export function resolvePromptDispatchMode(
  input: ResolvePromptDispatchInput
): PromptDispatchMode {
  if (!input.hasActiveAgent) {
    return 'send_idle';
  }

  const enqueueMode: PromptDispatchMode = input.supportsServerQueue
    ? 'enqueue_server'
    : 'enqueue_local';

  const awaitingPermission =
    input.isAwaitingPermission ||
    input.statusState === 'awaiting_permission' ||
    input.hasPendingPermissions ||
    input.hasPendingQuestions;

  if (awaitingPermission) {
    return enqueueMode;
  }

  if (input.isVoice === true) {
    return enqueueMode;
  }

  const foregroundRunning = isAgentForegroundRunning(
    input.isRunning,
    input.hasBackgroundTasks,
    input.statusLabel
  );

  if (!foregroundRunning) {
    return 'send_idle';
  }

  if (input.wantsSteer) {
    return 'steer';
  }

  return enqueueMode;
}

export interface CaretTriggerMatch {
  kind: 'slash' | 'mention';
  startIndex: number;
  endIndex: number;
  query: string;
  rawToken: string;
}

function isUnicodeWhitespace(ch: string): boolean {
  return /\s/.test(ch);
}

/**
 * Returns true when `ch` immediately preceding `@` acts as a word/script boundary that can
 * initiate an `@` mention (whitespace, CJK/kana/hangul text without spaces, fullwidth/ASCII
 * punctuation), while excluding ASCII email local-part characters (`[A-Za-z0-9._%+-]`),
 * path slashes (`/`), escapes (`\`), and repeated `@`.
 */
function isAtMentionBoundaryChar(ch: string): boolean {
  if (isUnicodeWhitespace(ch)) {
    return true;
  }
  return !/[A-Za-z0-9._%+\-/@\\]/.test(ch);
}

/**
 * Inspects only the token immediately to the left of `cursorPos`:
 * - `/` activates ONLY when preceded exclusively by whitespace (never mid-sentence or `\/`).
 * - `@` activates at start-of-input, immediately after any whitespace, or (when
 *   `allowNonWhitespaceAtBoundary` is `true`, the default for `OmniComposer`) immediately after
 *   CJK / fullwidth / punctuation characters so `"帮我看看@file"` opens `@` autocomplete without
 *   false-triggering on emails such as `foo@bar.com`.
 */
export function detectActiveTriggerAtCaret(
  text: string,
  cursorPos: number,
  allowNonWhitespaceAtBoundary: boolean = true
): CaretTriggerMatch | null {
  const end = Math.max(0, Math.min(cursorPos, text.length));
  let hasSlash = false;
  let hasAt = false;
  for (let i = end - 1; i >= 0; i--) {
    const ch = text.charAt(i);
    if (isUnicodeWhitespace(ch)) {
      break;
    }
    const atWhitespaceBoundary = i === 0 || isUnicodeWhitespace(text.charAt(i - 1));
    if (atWhitespaceBoundary) {
      if (ch === '/' && !hasSlash) {
        const prefix = text.slice(0, i);
        if (!/\S/.test(prefix)) {
          const query = text.slice(i + 1, end);
          return {
            kind: 'slash',
            startIndex: i,
            endIndex: end,
            query: query.toLowerCase(),
            rawToken: text.slice(i, end)
          };
        }
        return null;
      }
      if (ch === '@' && !hasAt) {
        const query = text.slice(i + 1, end);
        return {
          kind: 'mention',
          startIndex: i,
          endIndex: end,
          query: query.toLowerCase(),
          rawToken: text.slice(i, end)
        };
      }
      break;
    }
    if (
      allowNonWhitespaceAtBoundary &&
      ch === '@' &&
      !hasAt &&
      isAtMentionBoundaryChar(text.charAt(i - 1))
    ) {
      const query = text.slice(i + 1, end);
      return {
        kind: 'mention',
        startIndex: i,
        endIndex: end,
        query: query.toLowerCase(),
        rawToken: text.slice(i, end)
      };
    }
    if (ch === '/') {
      hasSlash = true;
    }
    if (ch === '@') {
      hasAt = true;
    }
  }
  return null;
}

/**
 * Strict whitespace-boundary trigger classifier matching the shared desktop vector fixture
 * (`composer-caret-vectors.json`, asserted by `OrbitPr3.test.ets::composerTriggerAt`).
 */
export function detectActiveTriggerKind(
  text: string,
  cursorPos: number
): 'slash' | 'mention' | null {
  const match = detectActiveTriggerAtCaret(text, cursorPos, false);
  return match !== null ? match.kind : null;
}

export const CONTEXT_OCCUPANCY_WARNING_THRESHOLD: number = 70;
export const CONTEXT_OCCUPANCY_CRITICAL_THRESHOLD: number = 90;

export type ContextOccupancyLevel = 'normal' | 'warning' | 'critical';

/**
 * Context occupancy thresholds strictly aligned with desktop (`70 / 90`), evaluated on
 * the RAW unrounded float percentage (`69.9 -> normal`, `70.0 -> warning`,
 * `89.5 -> warning`, `90.0 -> critical`).
 */
export function resolveContextOccupancyLevel(rawPercent: number): ContextOccupancyLevel {
  if (!Number.isFinite(rawPercent)) {
    return 'normal';
  }
  if (rawPercent >= CONTEXT_OCCUPANCY_CRITICAL_THRESHOLD) {
    return 'critical';
  }
  if (rawPercent >= CONTEXT_OCCUPANCY_WARNING_THRESHOLD) {
    return 'warning';
  }
  return 'normal';
}

export interface ComposerCaretState {
  caretOffset: number;
  selectionStart: number;
  selectionEnd: number;
  prevSelectionStart: number;
  prevSelectionEnd: number;
  hasUnconsumedSelection: boolean;
}

export function createInitialComposerCaretState(): ComposerCaretState {
  return {
    caretOffset: 0,
    selectionStart: 0,
    selectionEnd: 0,
    prevSelectionStart: 0,
    prevSelectionEnd: 0,
    hasUnconsumedSelection: false
  };
}

/**
 * Records a platform `onTextSelectionChange(start, end)` event without discarding a caret
 * position that arrives immediately BEFORE `onChange` (when `selectionEnd` may already
 * reflect the post-edit index, including `prevTextLen + delta`).
 */
export function reconcileComposerCaretOnSelection(
  state: ComposerCaretState,
  selectionStart: number,
  selectionEnd: number,
  currentTextLength: number
): ComposerCaretState {
  const safeStart = Math.max(0, Math.min(selectionStart, selectionEnd));
  const safeEnd = Math.max(0, Math.max(selectionStart, selectionEnd));
  // Deduplicate identical selection offset notifications so duplicate platform callbacks before
  // `onChange` never clobber `prevSelectionStart`/`prevSelectionEnd` (N4).
  if (safeStart === state.selectionStart && safeEnd === state.selectionEnd) {
    return {
      caretOffset: Math.min(safeEnd, currentTextLength),
      selectionStart: state.selectionStart,
      selectionEnd: state.selectionEnd,
      prevSelectionStart: state.prevSelectionStart,
      prevSelectionEnd: state.prevSelectionEnd,
      hasUnconsumedSelection: state.hasUnconsumedSelection
    };
  }
  return {
    caretOffset: Math.min(safeEnd, currentTextLength),
    selectionStart: safeStart,
    selectionEnd: safeEnd,
    prevSelectionStart: state.selectionStart,
    prevSelectionEnd: state.selectionEnd,
    hasUnconsumedSelection: true
  };
}

/**
 * Pure helper rolling back a failed optimistic queue reorder while preserving any items added
 * concurrently during the in-flight request (e.g. item C) and avoiding resurrecting items that
 * were explicitly deleted or consumed in the meantime (R3-06).
 */
export function rollbackQueueOrderPreservingNewItems<T>(
  currentItems: T[],
  previousOrderIds: string[],
  getId: (item: T) => string
): T[] {
  const byId: Map<string, T> = new Map<string, T>();
  const currentIds: string[] = [];
  for (let i = 0; i < currentItems.length; i++) {
    const id = getId(currentItems[i]);
    byId.set(id, currentItems[i]);
    currentIds.push(id);
  }
  const restored: T[] = [];
  for (let i = 0; i < previousOrderIds.length; i++) {
    const id = previousOrderIds[i];
    const existing = byId.get(id);
    if (existing !== undefined) {
      restored.push(existing);
      byId.delete(id);
    }
  }
  for (let i = 0; i < currentIds.length; i++) {
    const id = currentIds[i];
    const remaining = byId.get(id);
    if (remaining !== undefined) {
      restored.push(remaining);
      byId.delete(id);
    }
  }
  return restored;
}

/**
 * Reconciles `caretOffset` inside `onChange(nextText)` for BOTH platform callback orders:
 * - If `onTextSelectionChange` already arrived with the post-edit caret (e.g. mid-string
 *   insertion moving 2 -> 3 before `onChange` fires), keeps the reported selection position
 *   instead of double-adding `delta` (`3 -> 4`).
 * - If `onChange` arrives BEFORE `onTextSelectionChange`, shifts by `delta` cleanly.
 */
export function reconcileComposerCaretOnChange(
  state: ComposerCaretState,
  prevTextLength: number,
  nextTextLength: number
): ComposerCaretState {
  if (nextTextLength === 0) {
    return createInitialComposerCaretState();
  }
  const delta = nextTextLength - prevTextLength;
  let nextCaret: number;
  if (state.hasUnconsumedSelection) {
    const prevRangeLen = Math.max(0, state.prevSelectionEnd - state.prevSelectionStart);
    const expectedFromPriorSelection = state.prevSelectionStart + prevRangeLen + delta;
    const expectedCollapsedAfterReplace =
      state.prevSelectionStart + Math.max(0, nextTextLength - (prevTextLength - prevRangeLen));
    const alreadyReflectsEdit =
      state.selectionEnd === expectedFromPriorSelection ||
      state.selectionEnd === expectedCollapsedAfterReplace ||
      state.selectionEnd > prevTextLength;
    if (alreadyReflectsEdit) {
      nextCaret = Math.max(0, Math.min(nextTextLength, state.selectionEnd));
    } else if (state.caretOffset <= prevTextLength) {
      nextCaret = Math.max(0, Math.min(nextTextLength, state.caretOffset + delta));
    } else {
      nextCaret = nextTextLength;
    }
  } else if (state.caretOffset <= prevTextLength) {
    nextCaret = Math.max(0, Math.min(nextTextLength, state.caretOffset + delta));
  } else {
    nextCaret = nextTextLength;
  }
  return {
    caretOffset: nextCaret,
    selectionStart: nextCaret,
    selectionEnd: nextCaret,
    prevSelectionStart: nextCaret,
    prevSelectionEnd: nextCaret,
    hasUnconsumedSelection: false
  };
}

export type ServerQueueItemSyncState =
  | 'pending_server_confirm'
  | 'failed_retryable'
  | 'confirmed_queued';

export type ServerQueueMirrorReconcileAction =
  | 'keep_confirmed'
  | 'keep_unchanged'
  | 'mark_failed_retryable'
  | 'consumed_cleanup';

/**
 * Pure per-`queue_id` server-queue reconciliation (R4-06 / R5-05 / R5-06 / R7-04):
 * - NEVER promotes a client-local optimistic projection (`inOptimisticServerQueue = true`) into
 *   `'confirmed_queued'`, so an `RpcError` rollback never tricks the UI into deleting the item and
 *   unlinking its PNG preview;
 * - When an item has no in-flight operation and is not in the server queue, authoritative timeline
 *   confirmation (`timelineHasConfirmedMessageId = true` for `seq > 0` `UserPrompt` matching
 *   `u_q_<queue_id>`) takes precedence over stale `failed_retryable` or `isServerRejected` state
 *   so late authoritative `TimelineLive` settles the mirror cleanly and releases the PNG once;
 * - Explicit server rejection (`isServerRejected = true`) transitions to `'failed_retryable'`;
 * - NEVER treats an arbitrary `ag.latest_seq` advance as proof of consumption;
 * - Keeps `'failed_retryable'` items indefinitely until confirmed on timeline or explicitly
 *   retried, edited, or removed;
 * - Keeps `'pending_server_confirm'` items until EITHER an authoritative server row confirms them
 *   (`inAuthoritativeServerQueue = true`) OR the authoritative timeline contains a confirmed
 *   `seq > 0` `UserPrompt` matching the item's stable `messageId` (`u_q_<queue_id>`).
 */
export function reconcileServerQueueMirrorItem(
  inAuthoritativeServerQueue: boolean,
  inFlightOp: boolean,
  syncState: ServerQueueItemSyncState | undefined,
  timelineHasConfirmedMessageId: boolean,
  inOptimisticServerQueue: boolean = false,
  isServerRejected: boolean = false
): ServerQueueMirrorReconcileAction {
  if (inAuthoritativeServerQueue) {
    return 'keep_confirmed';
  }
  if (inOptimisticServerQueue) {
    return 'keep_unchanged';
  }
  if (inFlightOp) {
    return 'keep_unchanged';
  }
  if (timelineHasConfirmedMessageId) {
    return 'consumed_cleanup';
  }
  if (isServerRejected) {
    return 'mark_failed_retryable';
  }
  if (syncState === 'failed_retryable') {
    return 'keep_unchanged';
  }
  if (syncState === 'pending_server_confirm') {
    return 'keep_unchanged';
  }
  return 'consumed_cleanup';
}

export function shouldShowLocalQueueMirrorItem(
  inServerQueue: boolean,
  inFlightOp: boolean,
  syncState: ServerQueueItemSyncState | undefined
): boolean {
  if (inServerQueue) {
    return false;
  }
  return inFlightOp || syncState === 'pending_server_confirm' || syncState === 'failed_retryable';
}

let fallbackEntropyCounter: number = 0;

/**
 * Generates a high-entropy hex nonce for collision-free cross-device queue & message IDs (R5-08).
 */
export function generateRandomHexNonce(hexChars: number = 12): string {
  const targetLen = Math.max(4, Math.min(32, Math.floor(hexChars)));
  fallbackEntropyCounter = (fallbackEntropyCounter + 1) & 0x7fffffff;
  let out = '';
  let seed = (Date.now() ^ (fallbackEntropyCounter * 2654435761)) >>> 0;
  while (out.length < targetLen) {
    const r = Math.floor(Math.random() * 0x100000000) >>> 0;
    seed = ((seed ^ r) * 1664525 + 1013904223) >>> 0;
    const chunk = ((r ^ seed) >>> 0).toString(16).padStart(8, '0');
    out += chunk;
  }
  return out.slice(0, targetLen);
}

/**
 * Builds a cross-device collision-free queue ID combining timestamp, per-store instance nonce,
 * monotonic sequence, and fresh per-request entropy (R5-08).
 */
export function buildCrossDeviceUniqueQueueId(
  nowMs: number,
  instanceNonce: string,
  seq: number,
  entropyHex?: string
): string {
  const cleanInst = instanceNonce.trim().length > 0 ? instanceNonce.trim() : generateRandomHexNonce(8);
  const rand = entropyHex !== undefined && entropyHex.trim().length > 0
    ? entropyHex.trim()
    : generateRandomHexNonce(12);
  return `q_${nowMs}_${cleanInst}_${seq}_${rand}`;
}

/**
 * Pure composer text merge helper used for queued-item edit handoff (R4-07) and failed idle-send
 * restoration (R4-09), preserving any newly typed user text.
 */
export function mergeComposerTextParts(
  existingText: string,
  incomingText: string,
  prepend: boolean
): string {
  if (incomingText.length === 0) {
    return existingText;
  }
  if (existingText.trim().length === 0) {
    return incomingText;
  }
  return prepend ? `${incomingText}\n${existingText}` : `${existingText}\n${incomingText}`;
}

/**
 * Returns true when an ArkUI `TextArea.onSubmit` enter-key event represents an explicit send/action
 * submission rather than a newline insertion.
 */
export function shouldSubmitOnComposerEnterKey(enterKey: EnterKeyType): boolean {
  return enterKey !== EnterKeyType.NEW_LINE;
}

/**
 * Resolves a localized trilingual description for built-in Orbit slash commands while preserving
 * dynamic provider/MCP command descriptions (with backticks stripped) as a fallback.
 */
export function resolveLocalizedSlashCommandDesc(
  cmdId: string,
  fallbackDesc: string
): ResourceStr {
  const id = cmdId.trim().toLowerCase();
  if (id === 'fork') {
    return $r('app.string.slash_desc_fork');
  }
  if (id === 'btw') {
    return $r('app.string.slash_desc_btw');
  }
  if (id === 'plan') {
    return $r('app.string.slash_desc_plan');
  }
  if (id === 'goal') {
    return $r('app.string.slash_desc_goal');
  }
  if (id === 'review') {
    return $r('app.string.slash_desc_review');
  }
  if (id === 'diff') {
    return $r('app.string.slash_desc_diff');
  }
  if (id === 'files') {
    return $r('app.string.slash_desc_files');
  }
  if (id === 'browser') {
    return $r('app.string.slash_desc_browser');
  }
  if (id === 'compact') {
    return $r('app.string.slash_desc_compact');
  }
  if (id === 'export') {
    return $r('app.string.slash_desc_export');
  }
  if (id === 'copy') {
    return $r('app.string.slash_desc_copy');
  }
  if (id === 'fast') {
    return $r('app.string.slash_desc_fast');
  }
  if (id === 'orbit') {
    return $r('app.string.slash_desc_orbit');
  }
  if (id === 'orbit-handoff') {
    return $r('app.string.slash_desc_orbit_handoff');
  }
  if (id === 'orbit-committee') {
    return $r('app.string.slash_desc_orbit_committee');
  }
  if (id === 'orbit-advisor') {
    return $r('app.string.slash_desc_orbit_advisor');
  }
  if (id === 'supervised') {
    return $r('app.string.slash_desc_supervised');
  }
  if (id === 'auto') {
    return $r('app.string.slash_desc_auto');
  }
  if (id === 'edits') {
    return $r('app.string.slash_desc_edits');
  }
  if (id === 'full') {
    return $r('app.string.slash_desc_full');
  }
  if (id === 'terminal') {
    return $r('app.string.slash_desc_terminal');
  }
  if (id === 'new') {
    return $r('app.string.slash_desc_new');
  }
  if (id === 'settings') {
    return $r('app.string.slash_desc_settings');
  }
  return fallbackDesc.replace(/`/g, '');
}
