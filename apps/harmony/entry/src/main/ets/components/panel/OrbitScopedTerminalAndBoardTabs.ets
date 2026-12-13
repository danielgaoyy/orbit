import { LengthMetrics } from '@kit.ArkUI';
import {
  AgentCardDto,
  DevKeyItem,
  OrbitTerminalSlotViewState,
  RichBlockDto,
  TerminalRowDto,
  TerminalScreenDto,
  TerminalSpanDto,
  TerminalSummaryDto,
  WorkspaceEventRecordDto,
  applyTerminalScreenDelta,
  basenameOfPath,
  computeActiveWorkspaceConflicts,
  formatCompactRelativeTime,
  mergeBoardCasDraft,
  parsePeerHandleAliases,
  shortConflictFileLabel
} from '../../model/OrbitTypes';
import { writeClipboardText } from '../../model/OrbitDeviceBridge';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import {
  OrbitHarmonyStore,
  OrbitScopedBoardData,
  OrbitScopedBoardSaveOutcome
} from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  OrbitSidePanelTab,
  encodeSidePanelKeyTuple
} from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitInputModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitSpanMonoFont,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { RichMarkdownView } from '../stage/RichMarkdownView';
import {
  OrbitAgentListItem,
  mapAgentCardToListStatus,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveCompactAgentModelLabel
} from '../common/OrbitAgentListItem';

export interface OrbitScopedPeerRowProjection {
  peer: AgentCardDto;
  title: string;
  status: string;
  modelLabel: string;
  effortLabel: string;
  agentLabel: string;
  aliasesMeta: string;
  stableKey: string;
}

interface OrbitScopedTerminalRenderSpan {
  renderKey: string;
  text: string;
  fgColor: ResourceColor;
  bgColor: ResourceColor | null;
  bold: boolean;
  underline: boolean;
}

interface OrbitScopedTerminalRenderRow {
  rowKey: string;
  rowIndex: number;
  spans: OrbitScopedTerminalRenderSpan[];
}

interface OrbitScopedTerminalCachedRow {
  sourceRow: TerminalRowDto;
  cursorCol: number;
  rendered: OrbitScopedTerminalRenderRow;
}

interface OrbitScopedTerminalChipProjection {
  term: TerminalSummaryDto;
  label: string;
  compactKey: string;
  portraitKey: string;
}

interface OrbitScopedPtyChipParam {
  chip: OrbitScopedTerminalChipProjection;
}

interface OrbitScopedBoardEventProjection {
  stableKey: string;
  summary: string;
  metaLine: string;
}

interface OrbitScopedBoardConflictProjection {
  stableKey: string;
  summary: string;
  fileLabel: string;
  rawFilePath: string | null;
}

interface OrbitScopedTerminalCell {
  text: string;
  width: number;
}

const SCOPED_TERMINAL_SLOTS: number[] = [1, 2, 3];
// Rust `vt_color_to_hex(vt100::Color::Default, ...)` sentinels mapped to dual-mode `ORBIT_COLOR.terminal*` tokens.
const VT_DEFAULT_FG_HEX: string = '#E2E8F0';
const VT_DEFAULT_BG_HEX: string = '#090D16';

let cachedJumpBottomTransition: TransitionEffect | null = null;
let cachedModifierChipTransition: TransitionEffect | null = null;

function resolveJumpBottomTransition(reducedMotion: boolean): TransitionEffect {
  if (reducedMotion) {
    return TransitionEffect.IDENTITY;
  }
  if (cachedJumpBottomTransition === null) {
    cachedJumpBottomTransition = TransitionEffect.asymmetric(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 8 }))
        .combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
        .animation({
          duration: OrbitTheme.MOTION_UI.duration,
          curve: OrbitTheme.MOTION_UI.curve
        }),
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 6 }))
        .combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
        .animation({
          duration: OrbitTheme.MOTION_EXIT.duration,
          curve: OrbitTheme.MOTION_EXIT.curve
        })
    );
  }
  return cachedJumpBottomTransition;
}

function resolveModifierChipTransition(reducedMotion: boolean): TransitionEffect {
  if (reducedMotion) {
    return TransitionEffect.IDENTITY;
  }
  if (cachedModifierChipTransition === null) {
    const fast = OrbitTheme.MOTION_FAST;
    cachedModifierChipTransition = TransitionEffect.asymmetric(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
        .animation({
          duration: fast.duration,
          curve: fast.curve
        }),
      TransitionEffect.OPACITY
        .combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
        .animation({
          duration: fast.duration,
          curve: fast.curve
        })
    );
  }
  return cachedModifierChipTransition;
}

const SCOPED_TERMINAL_KEYBAR: DevKeyItem[] = [
  { id: 'esc', label: 'ESC', sequence: '\x1b', isModifier: false, a11yLabel: 'Escape key' },
  { id: 'tab', label: 'TAB', sequence: '\t', isModifier: false, a11yLabel: 'Tab key' },
  { id: 'ctrl', label: 'CTRL', sequence: '', isModifier: true, a11yLabel: 'Sticky Control modifier' },
  { id: 'alt', label: 'ALT', sequence: '', isModifier: true, a11yLabel: 'Sticky Alt modifier' },
  { id: 'ctrl_c', label: '^C', sequence: '\x03', isModifier: false, a11yLabel: 'Interrupt Control C' },
  { id: 'ctrl_d', label: '^D', sequence: '\x04', isModifier: false, a11yLabel: 'End of input Control D' },
  { id: 'ctrl_z', label: '^Z', sequence: '\x1a', isModifier: false, a11yLabel: 'Suspend Control Z' },
  { id: 'ctrl_l', label: '^L', sequence: '\x0c', isModifier: false, a11yLabel: 'Clear screen Control L' },
  { id: 'bksp', label: '⌫', sequence: '\x7f', isModifier: false, a11yLabel: 'Backspace raw byte' },
  { id: 'up', label: '↑', sequence: '\x1b[A', isModifier: false, a11yLabel: 'Up arrow' },
  { id: 'down', label: '↓', sequence: '\x1b[B', isModifier: false, a11yLabel: 'Down arrow' },
  { id: 'left', label: '←', sequence: '\x1b[D', isModifier: false, a11yLabel: 'Left arrow' },
  { id: 'right', label: '→', sequence: '\x1b[C', isModifier: false, a11yLabel: 'Right arrow' },
  { id: 'pipe', label: '|', sequence: '|', isModifier: false, a11yLabel: 'Pipe character' },
  { id: 'slash', label: '/', sequence: '/', isModifier: false, a11yLabel: 'Slash character' },
  { id: 'dash', label: '-', sequence: '-', isModifier: false, a11yLabel: 'Dash character' },
  { id: 'tilde', label: '~', sequence: '~', isModifier: false, a11yLabel: 'Tilde character' }
];

function codePointCellWidth(cp: number): number {
  if (
    cp < 0x20 ||
    (cp >= 0x7F && cp < 0xA0) ||
    (cp >= 0x0300 && cp <= 0x036F) ||
    (cp >= 0x1160 && cp <= 0x11FF) ||
    (cp >= 0x1AB0 && cp <= 0x1AFF) ||
    (cp >= 0x1DC0 && cp <= 0x1DFF) ||
    (cp >= 0x200B && cp <= 0x200F) ||
    (cp >= 0x202A && cp <= 0x202E) ||
    (cp >= 0x2060 && cp <= 0x206F) ||
    (cp >= 0x20D0 && cp <= 0x20FF) ||
    (cp >= 0xD7B0 && cp <= 0xD7FF) ||
    (cp >= 0xFE00 && cp <= 0xFE0F) ||
    (cp >= 0xFE20 && cp <= 0xFE2F) ||
    cp === 0xFEFF ||
    (cp >= 0xE0100 && cp <= 0xE01EF)
  ) {
    return 0;
  }
  if (
    (cp >= 0x1100 && cp <= 0x115F) ||
    cp === 0x2329 ||
    cp === 0x232A ||
    (cp >= 0x2E80 && cp <= 0x303E) ||
    (cp >= 0x3040 && cp <= 0xA4CF) ||
    (cp >= 0xAC00 && cp <= 0xD7A3) ||
    (cp >= 0xF900 && cp <= 0xFAFF) ||
    (cp >= 0xFE10 && cp <= 0xFE19) ||
    (cp >= 0xFE30 && cp <= 0xFE6F) ||
    (cp >= 0xFF00 && cp <= 0xFF60) ||
    (cp >= 0xFFE0 && cp <= 0xFFE6) ||
    (cp >= 0x1F300 && cp <= 0x1FAFF) ||
    (cp >= 0x20000 && cp <= 0x3FFFD)
  ) {
    return 2;
  }
  return 1;
}

function splitTerminalCells(text: string): OrbitScopedTerminalCell[] {
  const out: OrbitScopedTerminalCell[] = [];
  let i = 0;
  while (i < text.length) {
    const cp = text.codePointAt(i);
    const step = cp !== undefined && cp > 0xFFFF ? 2 : 1;
    const chunk = text.substring(i, i + step);
    const cellW = cp !== undefined ? codePointCellWidth(cp) : 1;
    if (cellW === 0 && out.length > 0) {
      out[out.length - 1].text += chunk;
    } else {
      out.push({ text: chunk, width: cellW > 0 ? cellW : 1 });
    }
    i += step;
  }
  return out;
}

function joinCellRange(cells: OrbitScopedTerminalCell[], start: number, end: number): string {
  let text = '';
  for (let i = start; i < end; i++) {
    text += cells[i].text;
  }
  return text;
}

/**
 * Scoped PTY Terminal tab (`kind === 'terminal'`).
 * - P1-1: Isolates lineInput, sticky modifiers, raw mode, and activeSlot per `(scopeKey, tab.hostId, tab.tabId)`.
 * - P1-3: Syncs chosen slot back into `tab.terminalSlot` so `terminal_changed` events for slots 2/3
 *   refresh live; includes render revision + row signature in `ForEach` keys so in-place DTO replacement
 *   always repaints.
 * - P1-8: Restores full ANSI colors, cursor block inversion, dynamic `onAreaChange` PTY resize,
 *   Raw/Line mode, sticky CTRL/ALT + VT100 keybar, hardware keys, Copy, Quote, and terminal attach/kill.
 */
@ComponentV2
export struct OrbitScopedTerminalTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private activeSlot: number = 1;
  @Local private screen: TerminalScreenDto | null = null;
  @Local private renderedRows: OrbitScopedTerminalRenderRow[] = [];
  @Local private activeDeltaRevision: number = 0;
  @Local private lineInput: string = '';
  @Local private rawMode: boolean = false;
  @Local private ctrlSticky: boolean = false;
  @Local private altSticky: boolean = false;
  @Local private copiedFeedback: boolean = false;
  @Local private copiedSymbolTrigger: number = 0;
  @Local private gridCols: number = 80;
  @Local private gridRows: number = 24;
  @Local private isTerminalScrolledUp: boolean = false;

  private lastTargetKey: string = '';
  private lastConsumedRevision: number = 0;
  private copiedTimerId: number = -1;
  private autoScrollTimerId: number = -1;
  private reloadTimerId: number = -1;
  private disposed: boolean = false;
  private terminalScroller: Scroller = new Scroller();
  private cachedScrollbackSource: string[] | null = null;
  private cachedScrollbackRows: OrbitScopedTerminalRenderRow[] = [];
  private cachedViewportRowByIndex: Map<number, OrbitScopedTerminalCachedRow> =
    new Map<number, OrbitScopedTerminalCachedRow>();
  private slotStateByKey: Map<string, OrbitTerminalSlotViewState> = new Map<string, OrbitTerminalSlotViewState>();
  private readonly terminalInputMod: OrbitInputModifier = orbitInputMono(
    ORBIT_COLOR.fgPrimary,
    ORBIT_COLOR.fgMuted,
    ORBIT_COLOR.recessed
  );
  // Retained as @Local because ArkUI V2 @Monitor('store.terminalPanelRevision') requires a decorated path root.
  @Local private store: OrbitHarmonyStore = orbitRuntime();

  @Computed
  get isCompactLandscape(): boolean {
    return this.store.windowWidthVp > this.store.windowHeightVp && this.store.windowHeightVp < 540;
  }

  private effectiveScopeKey(): string {
    const clean = this.scopeKey.trim();
    return clean.length > 0 ? clean : this.store.sidePanelStore.activeScopeKey;
  }

  private currentTargetKey(): string {
    return encodeSidePanelKeyTuple(['pty_tab', this.effectiveScopeKey(), this.tab.hostId.trim(), this.tab.tabId]);
  }

  private slotStateKeyFor(targetKey: string, slotNum: number): string {
    const clamped = Math.max(1, Math.min(3, Math.floor(slotNum)));
    return encodeSidePanelKeyTuple(['pty_slot', targetKey, String(clamped)]);
  }

  private saveSlotState(targetKey: string, slotNum: number): void {
    if (targetKey.length === 0) {
      return;
    }
    const key = this.slotStateKeyFor(targetKey, slotNum);
    this.slotStateByKey.set(key, {
      screen: this.screen,
      revision: this.activeDeltaRevision,
      lastRequestedRevision: this.lastConsumedRevision,
      lineInput: this.lineInput,
      rawMode: this.rawMode,
      ctrlSticky: this.ctrlSticky,
      altSticky: this.altSticky
    });
  }

  private restoreSlotState(targetKey: string, slotNum: number): void {
    const key = this.slotStateKeyFor(targetKey, slotNum);
    const saved = this.slotStateByKey.get(key);
    const persistedDraft = this.store.getTerminalLineInputDraft(key);
    if (saved !== undefined) {
      this.screen = saved.screen;
      this.activeDeltaRevision = saved.revision;
      this.lastConsumedRevision = saved.lastRequestedRevision;
      this.lineInput = saved.lineInput.length > 0 ? saved.lineInput : persistedDraft;
      this.rawMode = saved.rawMode;
      this.ctrlSticky = saved.ctrlSticky;
      this.altSticky = saved.altSticky;
    } else {
      this.screen = null;
      this.activeDeltaRevision = 0;
      this.lastConsumedRevision = 0;
      this.lineInput = persistedDraft;
      this.rawMode = false;
      this.ctrlSticky = false;
      this.altSticky = false;
    }
  }

  private resolveTabInitialSlot(): number {
    const raw = (this.tab.terminalSlot !== undefined && this.tab.terminalSlot !== null && this.tab.terminalSlot > 0)
      ? this.tab.terminalSlot
      : 1;
    return Math.max(1, Math.min(3, raw));
  }

  private clearTerminalRenderCache(): void {
    this.cachedScrollbackSource = null;
    this.cachedScrollbackRows = [];
    this.cachedViewportRowByIndex.clear();
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastTargetKey = this.currentTargetKey();
    this.activeSlot = this.resolveTabInitialSlot();
    this.restoreSlotState(this.lastTargetKey, this.activeSlot);
    this.clearTerminalRenderCache();
    if (this.tab.hostId.trim().length > 0) {
      this.store.ensureScopedHostDetailAsync(this.tab.hostId);
    }
    this.reloadScreen(false, undefined, true);
  }

  private clearReloadTimer(): void {
    if (this.reloadTimerId !== -1) {
      clearTimeout(this.reloadTimerId);
      this.reloadTimerId = -1;
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearReloadTimer();
    this.saveSlotState(this.lastTargetKey, this.activeSlot);
    this.store.shellStore.setTerminalFocused(false);
    this.store.shellStore.setTextInputFocused(false);
    if (this.autoScrollTimerId !== -1) {
      clearTimeout(this.autoScrollTimerId);
      this.autoScrollTimerId = -1;
    }
    if (this.copiedTimerId !== -1) {
      clearTimeout(this.copiedTimerId);
      this.copiedTimerId = -1;
    }
  }

  @Monitor('tab', 'scopeKey', 'store.terminalPanelRevision')
  onDataChanged(_mon: IMonitor): void {
    const nextKey = this.currentTargetKey();
    let targetChanged = false;
    if (nextKey !== this.lastTargetKey) {
      targetChanged = true;
      this.clearReloadTimer();
      this.saveSlotState(this.lastTargetKey, this.activeSlot);
      this.lastTargetKey = nextKey;
      this.activeSlot = this.resolveTabInitialSlot();
      this.restoreSlotState(nextKey, this.activeSlot);
      this.clearTerminalRenderCache();
      if (this.tab.hostId.trim().length > 0) {
        this.store.ensureScopedHostDetailAsync(this.tab.hostId);
      }
    }
    if (targetChanged) {
      this.reloadScreen(false, undefined, true);
      return;
    }
    // Coalesce high-frequency PTY delta bursts to <= 60Hz so ArkUI never rebuilds terminal rows
    // multiple times within a single display frame.
    if (this.reloadTimerId !== -1) {
      return;
    }
    this.reloadTimerId = setTimeout((): void => {
      this.reloadTimerId = -1;
      if (!this.disposed) {
        this.reloadScreen(false, undefined, false);
      }
    }, 16);
  }

  private reloadScreen(
    forceReset: boolean = false,
    sinceOverride?: number,
    forceRebuild: boolean = false
  ): void {
    const cleanHost = this.tab.hostId.trim();
    const targetKey = this.currentTargetKey();
    const slot = Math.max(1, Math.min(3, this.activeSlot));
    if (cleanHost.length === 0) {
      this.screen = null;
      this.activeDeltaRevision = 0;
      this.lastConsumedRevision = 0;
      this.saveSlotState(targetKey, slot);
      this.clearTerminalRenderCache();
      this.renderedRows = [];
      return;
    }
    const prevScreen = forceReset ? null : this.screen;
    let sinceRev = forceReset
      ? 0
      : (sinceOverride !== undefined ? sinceOverride : this.activeDeltaRevision);
    // P1-1: If this consumer's own cursor ever regresses below its high watermark, request a clean reset (0).
    if (!forceReset && sinceRev > 0 && sinceRev < this.lastConsumedRevision) {
      sinceRev = 0;
    }
    const delta = this.store.loadScopedTerminalDelta(cleanHost, slot, sinceRev);
    if (delta !== null) {
      const applied = applyTerminalScreenDelta(sinceRev === 0 ? null : prevScreen, sinceRev, delta);
      const cursorMoved = prevScreen === null ||
        prevScreen.cursor_row !== applied.screen.cursor_row ||
        prevScreen.cursor_col !== applied.screen.cursor_col;
      const scrollbackChanged = prevScreen === null ||
        prevScreen.scrollback_lines !== applied.screen.scrollback_lines;
      this.screen = applied.screen;
      this.activeDeltaRevision = applied.revision;
      this.lastConsumedRevision = delta.reset || sinceRev === 0
        ? applied.revision
        : Math.max(this.lastConsumedRevision, applied.revision);
      this.saveSlotState(targetKey, slot);
      const screenMutated = delta.reset || applied.updatedRowCount > 0 || cursorMoved ||
        scrollbackChanged || forceReset || sinceRev === 0;
      if (screenMutated || forceRebuild) {
        this.rebuildRenderedRows();
      }
      if (screenMutated) {
        this.scheduleTerminalAutoScroll();
      }
      return;
    }
    const fallback = this.store.loadScopedTerminalScreen(cleanHost, slot);
    this.screen = fallback;
    this.activeDeltaRevision = 0;
    this.lastConsumedRevision = 0;
    this.saveSlotState(targetKey, slot);
    this.rebuildRenderedRows();
    this.scheduleTerminalAutoScroll();
  }

  private scheduleTerminalAutoScroll(): void {
    if (this.disposed || this.isTerminalScrolledUp || this.autoScrollTimerId !== -1) {
      return;
    }
    this.autoScrollTimerId = setTimeout((): void => {
      this.autoScrollTimerId = -1;
      if (this.disposed || this.isTerminalScrolledUp) {
        return;
      }
      const total = this.renderedRows.length;
      if (total > 0) {
        try {
          this.terminalScroller.scrollToIndex(total - 1, false, ScrollAlign.END);
        } catch (_err) {
          // Ignore transient scroller lifecycle errors.
        }
      }
    }, 16);
  }

  private formatPtyChipLabel(term: TerminalSummaryDto, tIdx: number): string {
    const cleanTitle = term.title.trim();
    const dirName = basenameOfPath(term.cwd);
    if (cleanTitle.length > 0 && cleanTitle.toLowerCase() !== 'orbit pty') {
      return `#${tIdx + 1} · ${cleanTitle}`;
    }
    return dirName.length > 0 ? `#${tIdx + 1} · ${dirName}` : `PTY #${tIdx + 1}`;
  }

  private confirmKillTerminal(term: TerminalSummaryDto, label: string): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.terminal_kill_confirm_title'),
      message: $r('app.string.terminal_kill_confirm_body', label),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        action: (): void => {}
      },
      secondaryButton: {
        value: $r('app.string.terminal_kill_confirm_action'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.store.killScopedTerminal(this.tab.hostId, term.terminal_id);
        }
      }
    });
  }

  private copyTerminalScreen(): void {
    const text = this.store.extractTerminalScreenPlainText(this.screen);
    if (text.length === 0) {
      this.store.showToastResource($r('app.string.terminal_buffer_empty'), true);
      return;
    }
    if (writeClipboardText(text)) {
      this.store.showToastResource($r('app.string.terminal_copied_toast'), false);
      this.store.triggerHapticPreset('selection');
      this.copiedFeedback = true;
      this.copiedSymbolTrigger += 1;
      if (this.copiedTimerId !== -1) {
        clearTimeout(this.copiedTimerId);
      }
      this.copiedTimerId = setTimeout((): void => {
        this.copiedTimerId = -1;
        if (!this.disposed) {
          this.copiedFeedback = false;
          this.copiedSymbolTrigger += 1;
        }
      }, 1500);
    } else {
      this.store.showToastResource($r('app.string.toast_copy_failed'), true);
      this.store.triggerHapticPreset('warning');
    }
  }

  private selectSlot(slotNum: number): void {
    const clamped = Math.max(1, Math.min(3, slotNum));
    const targetKey = this.currentTargetKey();
    const slotChanged = clamped !== this.activeSlot;
    if (slotChanged) {
      this.saveSlotState(targetKey, this.activeSlot);
      this.activeSlot = clamped;
      this.restoreSlotState(targetKey, clamped);
      this.clearTerminalRenderCache();
    }
    this.store.sidePanelStore.updateTabTerminalSlot(
      this.effectiveScopeKey(),
      this.tab.hostId,
      this.tab.tabId,
      clamped
    );
    this.store.triggerHapticPreset('selection');
    this.reloadScreen(false, undefined, slotChanged);
    if (this.gridCols >= 24 && this.gridRows >= 8) {
      this.store.resizeScopedTerminalIfChanged(this.tab.hostId, clamped, this.gridCols, this.gridRows);
    }
  }

  @Computed
  get terminals(): TerminalSummaryDto[] {
    const detail = this.store.getScopedHostDetail(this.tab.hostId);
    return detail !== null ? detail.terminals : [];
  }

  @Computed
  get terminalChips(): OrbitScopedTerminalChipProjection[] {
    const list = this.terminals;
    const hostId = this.tab.hostId;
    const out: OrbitScopedTerminalChipProjection[] = [];
    for (let i = 0; i < list.length; i++) {
      const term = list[i];
      const label = this.formatPtyChipLabel(term, i);
      out.push({
        term: term,
        label: label,
        compactKey: `sterm_compact_${hostId}_${term.terminal_id}_${label}`,
        portraitKey: `sterm_${hostId}_${term.terminal_id}_${label}`
      });
    }
    return out;
  }

  @Computed
  get activeTerminalId(): string {
    const detail = this.store.getScopedHostDetail(this.tab.hostId);
    return detail !== null && detail.active_terminal_id !== null ? detail.active_terminal_id : '';
  }

  private appendStyledSpan(
    target: OrbitScopedTerminalRenderSpan[],
    rowIndex: number,
    text: string,
    rawFg: ResourceColor,
    rawFgTag: string,
    rawBg: ResourceColor | null,
    rawBgTag: string,
    defaultBg: ResourceColor,
    defaultBgTag: string,
    invertForCursor: boolean,
    bold: boolean,
    underline: boolean
  ): void {
    if (text.length === 0) {
      return;
    }
    const fgColor: ResourceColor = invertForCursor ? (rawBg !== null ? rawBg : defaultBg) : rawFg;
    const fgTag = invertForCursor ? (rawBgTag.length > 0 ? rawBgTag : defaultBgTag) : rawFgTag;
    const bgColor: ResourceColor | null = invertForCursor ? rawFg : rawBg;
    const bgTag = invertForCursor ? rawFgTag : rawBgTag;
    const idx = target.length;
    target.push({
      renderKey: `${rowIndex}|${idx}|${fgTag}|${bgTag}|${bold ? 1 : 0}|${underline ? 1 : 0}|${text}`,
      text: text,
      fgColor: fgColor,
      bgColor: bgColor,
      bold: bold,
      underline: underline
    });
  }

  private buildRenderedRow(
    row: TerminalRowDto,
    cursorCol: number,
    defaultFg: ResourceColor,
    defaultBg: ResourceColor
  ): OrbitScopedTerminalRenderRow {
    const spans: OrbitScopedTerminalRenderSpan[] = [];
    const defaultFgTag = 'dfg';
    const defaultBgTag = 'dbg';
    const hasCursorOnRow = cursorCol >= 0;
    let colOffset = 0;
    let plainSig = '';
    let styleSig = '';

    for (let s = 0; s < row.spans.length; s++) {
      const sp: TerminalSpanDto = row.spans[s];
      plainSig += sp.text;

      let rawFg: ResourceColor = defaultFg;
      let rawFgTag = defaultFgTag;
      if (sp.fg_hex.length > 0 && sp.fg_hex !== VT_DEFAULT_FG_HEX) {
        if (sp.fg_hex === VT_DEFAULT_BG_HEX) {
          rawFg = defaultBg;
          rawFgTag = defaultBgTag;
        } else {
          rawFg = sp.fg_hex;
          rawFgTag = sp.fg_hex;
        }
      }

      let rawBg: ResourceColor | null = null;
      let rawBgTag = '';
      if (sp.bg_hex !== null && sp.bg_hex.length > 0 && sp.bg_hex !== VT_DEFAULT_BG_HEX) {
        if (sp.bg_hex === VT_DEFAULT_FG_HEX && sp.inverse) {
          rawBg = defaultFg;
          rawBgTag = defaultFgTag;
        } else {
          rawBg = sp.bg_hex;
          rawBgTag = sp.bg_hex;
        }
      }

      if (rawFgTag !== defaultFgTag || rawBgTag.length > 0 || sp.bold || sp.underline) {
        styleSig += `${s}:${sp.text.length}:${rawFgTag}:${rawBgTag}:${sp.bold ? 1 : 0}${sp.underline ? 1 : 0};`;
      }

      if (!hasCursorOnRow) {
        this.appendStyledSpan(
          spans, row.row_index, sp.text,
          rawFg, rawFgTag, rawBg, rawBgTag, defaultBg, defaultBgTag, false, sp.bold, sp.underline
        );
        continue;
      }

      const cells = splitTerminalCells(sp.text);
      let spanCols = 0;
      let cursorCellIdx = -1;
      for (let c = 0; c < cells.length; c++) {
        const cellStart = colOffset + spanCols;
        const cellEnd = cellStart + cells[c].width;
        if (cursorCol >= cellStart && cursorCol < cellEnd) {
          cursorCellIdx = c;
        }
        spanCols += cells[c].width;
      }

      if (cursorCellIdx >= 0) {
        if (cursorCellIdx > 0) {
          this.appendStyledSpan(
            spans, row.row_index, joinCellRange(cells, 0, cursorCellIdx),
            rawFg, rawFgTag, rawBg, rawBgTag, defaultBg, defaultBgTag, false, sp.bold, sp.underline
          );
        }
        this.appendStyledSpan(
          spans, row.row_index, cells[cursorCellIdx].text,
          rawFg, rawFgTag, rawBg, rawBgTag, defaultBg, defaultBgTag, true, sp.bold, sp.underline
        );
        if (cursorCellIdx + 1 < cells.length) {
          this.appendStyledSpan(
            spans, row.row_index, joinCellRange(cells, cursorCellIdx + 1, cells.length),
            rawFg, rawFgTag, rawBg, rawBgTag, defaultBg, defaultBgTag, false, sp.bold, sp.underline
          );
        }
      } else {
        this.appendStyledSpan(
          spans, row.row_index, sp.text,
          rawFg, rawFgTag, rawBg, rawBgTag, defaultBg, defaultBgTag, false, sp.bold, sp.underline
        );
      }

      colOffset += spanCols;
    }

    if (hasCursorOnRow && cursorCol >= colOffset) {
      const padCount = cursorCol - colOffset;
      if (padCount > 0) {
        this.appendStyledSpan(
          spans, row.row_index, ' '.repeat(padCount),
          defaultFg, defaultFgTag, null, '', defaultBg, defaultBgTag, false, false, false
        );
      }
      this.appendStyledSpan(
        spans, row.row_index, ' ',
        defaultFg, defaultFgTag, null, '', defaultBg, defaultBgTag, true, false, false
      );
    } else if (spans.length === 0) {
      this.appendStyledSpan(
        spans, row.row_index, ' ',
        defaultFg, defaultFgTag, null, '', defaultBg, defaultBgTag, false, false, false
      );
    }

    // Style-aware stable content-fingerprinted key so color/inverse-only TUI updates repaint accurately
    // while unchanged rows reuse cached render objects in O(1).
    return {
      rowKey: `sr_${row.row_index}_${cursorCol}_${styleSig}|${plainSig}`,
      rowIndex: row.row_index,
      spans: spans
    };
  }

  private rebuildRenderedRows(): void {
    const screen = this.screen;
    const scrollback: string[] = screen !== null && screen.scrollback_lines !== undefined
      ? screen.scrollback_lines
      : [];
    if (screen === null || (screen.rows_data.length === 0 && scrollback.length === 0)) {
      this.clearTerminalRenderCache();
      this.renderedRows = [];
      return;
    }
    const defaultFg = ORBIT_COLOR.terminalFg;
    const defaultBg = ORBIT_COLOR.terminalBg;
    const out: OrbitScopedTerminalRenderRow[] = [];

    // Prepend real scrollback history lines above the active viewport (BUG-012), memoizing unchanged entries.
    let sbRows: OrbitScopedTerminalRenderRow[];
    if (scrollback === this.cachedScrollbackSource) {
      sbRows = this.cachedScrollbackRows;
    } else {
      const prevSrc = this.cachedScrollbackSource;
      const prevRows = this.cachedScrollbackRows;
      const nextSbRows: OrbitScopedTerminalRenderRow[] = [];
      const sbLen = scrollback.length;
      for (let sIdx = 0; sIdx < sbLen; sIdx++) {
        const lineText = scrollback[sIdx];
        const expectedRowIndex = -(sbLen - sIdx);
        if (
          prevSrc !== null &&
          sIdx < prevSrc.length &&
          sIdx < prevRows.length &&
          prevSrc[sIdx] === lineText &&
          prevRows[sIdx].rowIndex === expectedRowIndex
        ) {
          nextSbRows.push(prevRows[sIdx]);
        } else {
          const textVal = lineText.length > 0 ? lineText : ' ';
          nextSbRows.push({
            rowKey: `sb_${sIdx}_${textVal}`,
            rowIndex: expectedRowIndex,
            spans: [
              {
                renderKey: `sb_${sIdx}_${textVal.length}`,
                text: textVal,
                fgColor: defaultFg,
                bgColor: null,
                bold: false,
                underline: false
              }
            ]
          });
        }
      }
      this.cachedScrollbackSource = scrollback;
      this.cachedScrollbackRows = nextSbRows;
      sbRows = nextSbRows;
    }
    for (let sIdx = 0; sIdx < sbRows.length; sIdx++) {
      out.push(sbRows[sIdx]);
    }

    const rows = screen.rows_data;
    const cursorVisible = screen.cols > 0;
    const cursorRow = cursorVisible ? screen.cursor_row : -1;
    const cursorCol = cursorVisible && screen.cursor_col >= 0
      ? Math.min(screen.cursor_col, screen.cols - 1)
      : -1;
    if (this.cachedViewportRowByIndex.size > rows.length) {
      const validIndices: Set<number> = new Set<number>();
      for (let i = 0; i < rows.length; i++) {
        validIndices.add(rows[i].row_index);
      }
      this.cachedViewportRowByIndex.forEach((_entry: OrbitScopedTerminalCachedRow, key: number): void => {
        if (!validIndices.has(key)) {
          this.cachedViewportRowByIndex.delete(key);
        }
      });
    }
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i];
      const rowCursorCol = row.row_index === cursorRow ? cursorCol : -1;
      const cached = this.cachedViewportRowByIndex.get(row.row_index);
      if (cached !== undefined && cached.sourceRow === row && cached.cursorCol === rowCursorCol) {
        out.push(cached.rendered);
      } else {
        const rendered = this.buildRenderedRow(row, rowCursorCol, defaultFg, defaultBg);
        this.cachedViewportRowByIndex.set(row.row_index, {
          sourceRow: row,
          cursorCol: rowCursorCol,
          rendered: rendered
        });
        out.push(rendered);
      }
    }
    this.renderedRows = out;
  }

  private sendWithStickyModifiers(raw: string): void {
    const host = this.tab.hostId.trim();
    if (host.length === 0 || raw.length === 0) {
      return;
    }
    if (this.ctrlSticky && raw.length === 1) {
      const upper = raw.toUpperCase().charCodeAt(0);
      if (upper >= 64 && upper <= 95) {
        const ctrlByte = upper - 64;
        const payload = this.altSticky ? new Uint8Array([0x1B, ctrlByte]) : new Uint8Array([ctrlByte]);
        this.ctrlSticky = false;
        this.altSticky = false;
        this.store.sendScopedTerminalBytes(host, this.activeSlot, payload);
        return;
      }
      this.ctrlSticky = false;
    }
    if (this.altSticky) {
      this.altSticky = false;
      this.store.sendScopedTerminalUtf8(host, this.activeSlot, `\x1b${raw}`);
      return;
    }
    this.store.sendScopedTerminalUtf8(host, this.activeSlot, raw);
  }

  private handleWillInsert(info: InsertValue): boolean {
    if (this.rawMode) {
      if (info.insertValue.length > 0) {
        this.sendWithStickyModifiers(info.insertValue);
        this.store.triggerHapticPreset('selection');
      }
      return false;
    }
    if (this.ctrlSticky || this.altSticky) {
      if (info.insertValue.length === 1) {
        this.sendWithStickyModifiers(info.insertValue);
        this.store.triggerHapticPreset('selection');
        return false;
      }
      this.ctrlSticky = false;
      this.altSticky = false;
    }
    return true;
  }

  private handleRawHardwareKey(event: KeyEvent): void {
    if (!this.rawMode || event.type !== KeyType.Down) {
      return;
    }
    const host = this.tab.hostId.trim();
    if (host.length === 0) {
      return;
    }
    if (event.keyCode === 2055) {
      this.store.sendScopedTerminalBytes(host, this.activeSlot, new Uint8Array([0x7F]));
    } else if (event.keyCode === 2054) {
      this.store.sendScopedTerminalBytes(host, this.activeSlot, new Uint8Array([0x0D]));
    } else if (event.keyCode === 2049) {
      this.store.sendScopedTerminalBytes(host, this.activeSlot, new Uint8Array([0x09]));
    } else if (event.keyCode === 2070) {
      this.store.sendScopedTerminalBytes(host, this.activeSlot, new Uint8Array([0x1B]));
    } else if (event.keyCode === 2012) {
      this.store.sendScopedTerminalUtf8(host, this.activeSlot, '\x1b[A');
    } else if (event.keyCode === 2013) {
      this.store.sendScopedTerminalUtf8(host, this.activeSlot, '\x1b[B');
    } else if (event.keyCode === 2014) {
      this.store.sendScopedTerminalUtf8(host, this.activeSlot, '\x1b[D');
    } else if (event.keyCode === 2015) {
      this.store.sendScopedTerminalUtf8(host, this.activeSlot, '\x1b[C');
    }
  }

  private handleDevKeyTap(item: DevKeyItem): void {
    if (item.id === 'ctrl') {
      this.ctrlSticky = !this.ctrlSticky;
      this.store.triggerHapticPreset('selection');
      return;
    }
    if (item.id === 'alt') {
      this.altSticky = !this.altSticky;
      this.store.triggerHapticPreset('selection');
      return;
    }
    const host = this.tab.hostId.trim();
    if (host.length === 0) {
      return;
    }
    if (item.id === 'bksp') {
      this.store.sendScopedTerminalBytes(host, this.activeSlot, new Uint8Array([0x7F]));
    } else {
      this.sendWithStickyModifiers(item.sequence);
    }
    this.store.triggerHapticPreset('selection');
  }

  private submitCommand(): void {
    const host = this.tab.hostId.trim();
    if (host.length === 0) {
      return;
    }
    if (this.rawMode) {
      this.store.sendScopedTerminalBytes(host, this.activeSlot, new Uint8Array([0x0D]));
      this.store.triggerHapticPreset('selection');
      return;
    }
    if (this.ctrlSticky || this.altSticky) {
      this.sendWithStickyModifiers('\r');
      this.store.triggerHapticPreset('selection');
      return;
    }
    const cmd = this.lineInput;
    this.lineInput = '';
    this.store.setTerminalLineInputDraft(this.slotStateKeyFor(this.currentTargetKey(), this.activeSlot), '');
    this.saveSlotState(this.currentTargetKey(), this.activeSlot);
    this.isTerminalScrolledUp = false;
    this.store.sendScopedTerminalUtf8(host, this.activeSlot, `${cmd}\r`);
    this.store.triggerHapticPreset('selection');
    this.reloadScreen();
  }

  private armedModifierLabel(): string {
    if (this.ctrlSticky && this.altSticky) {
      return 'CTRL+ALT';
    }
    if (this.ctrlSticky) {
      return 'CTRL';
    }
    return 'ALT';
  }

  private disarmStickyModifiers(): void {
    this.ctrlSticky = false;
    this.altSticky = false;
    this.store.triggerHapticPreset('selection');
  }

  private inputPlaceholder(): ResourceStr {
    if (this.ctrlSticky && this.altSticky) {
      return 'CTRL+ALT + key…';
    }
    if (this.ctrlSticky) {
      return 'CTRL + key…';
    }
    if (this.altSticky) {
      return 'ALT + key…';
    }
    return this.rawMode
      ? $r('app.string.terminal_raw_placeholder')
      : $r('app.string.terminal_line_placeholder');
  }

  @Builder
  private renderPtyChip(param: OrbitScopedPtyChipParam) {
    Row({ space: 0 }) {
      Button({ type: ButtonType.Normal, stateEffect: true }) {
        Text(param.chip.label)
          .attributeModifier(
            orbitTextMono(
              this.activeTerminalId === param.chip.term.terminal_id
                ? ORBIT_COLOR.accentPrimary
                : ORBIT_COLOR.fgSecondary,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 168 })
      }
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_XS, top: 6, bottom: 6 })
      .backgroundColor(Color.Transparent)
      .accessibilitySelected(this.activeTerminalId === param.chip.term.terminal_id)
      .onClick((): void => {
        this.store.attachScopedTerminal(this.tab.hostId, param.chip.term.terminal_id, this.activeSlot);
        this.reloadScreen(true);
      })

      Button({ type: ButtonType.Normal, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(12)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.iconSecondary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(Color.Transparent)
      .accessibilityText($r('app.string.terminal_close_pty_a11y', param.chip.label))
      .onClick((): void => {
        this.confirmKillTerminal(param.chip.term, param.chip.label);
      })
    }
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .backgroundColor(
      this.activeTerminalId === param.chip.term.terminal_id
        ? ORBIT_COLOR.accentPrimarySoft
        : ORBIT_COLOR.listCard
    )
    .borderRadius(OrbitTokens.RADIUS_MD)
    .clip(true)
    .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Column({ space: OrbitTokens.SPACE_XS }) {
      // Top toolbar: Slots 1..3 + Raw/Line + Copy + Quote + New Shell (+ merged PTY chips in compact landscape)
      Scroll() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          ForEach(
            SCOPED_TERMINAL_SLOTS,
            (slotNum: number): void => {
              Button($r('app.string.terminal_slot_label', slotNum), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(
                    this.activeSlot === slotNum
                      ? ORBIT_COLOR.onAccent
                      : ORBIT_COLOR.fgSecondary,
                    this.activeSlot === slotNum
                      ? ORBIT_COLOR.accentPrimaryFill
                      : ORBIT_COLOR.subtleSurface
                  )
                )
                .constraintSize({ minWidth: OrbitTokens.HIT_COMPACT, minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .accessibilitySelected(this.activeSlot === slotNum)
                .onClick((): void => {
                  this.selectSlot(slotNum);
                })
            },
            (slotNum: number): string => `tslot_${slotNum}`
          )

          Button(
            this.rawMode ? $r('app.string.terminal_mode_raw') : $r('app.string.terminal_mode_line'),
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .attributeModifier(
              orbitButtonMeta(
                this.rawMode ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgPrimary,
                this.rawMode ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.subtleSurface
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .accessibilitySelected(this.rawMode)
            .onClick((): void => {
              const slotKey = this.slotStateKeyFor(this.currentTargetKey(), this.activeSlot);
              if (!this.rawMode) {
                // Entering raw mode: preserve pending line-mode draft instead of wiping it (BUG-010).
                this.store.setTerminalLineInputDraft(slotKey, this.lineInput);
                this.rawMode = true;
                this.lineInput = '';
              } else {
                this.rawMode = false;
                this.lineInput = this.store.getTerminalLineInputDraft(slotKey);
              }
              this.saveSlotState(this.currentTargetKey(), this.activeSlot);
              this.store.triggerHapticPreset('selection');
            })

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph(
              this.copiedFeedback
                ? $r('sys.symbol.checkmark')
                : $r('sys.symbol.doc_text_on_doc_text')
            )
              .fontSize(16)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.copiedFeedback
                  ? ORBIT_COLOR.statusDirect
                  : ORBIT_COLOR.iconPrimary
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .symbolEffect(
                new ReplaceSymbolEffect(EffectScope.WHOLE),
                this.store.shellStore.reducedMotion ? 0 : this.copiedSymbolTrigger
              )
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(
            this.copiedFeedback ? ORBIT_COLOR.statusDirectSoft : ORBIT_COLOR.subtleSurface
          )
          .accessibilityText($r('app.string.terminal_copy_output_a11y'))
          .onClick((): void => {
            this.copyTerminalScreen();
          })

          Button($r('app.string.action_quote'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.accentPrimarySoft))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .accessibilityText($r('app.string.terminal_quote_output_a11y'))
            .onClick((): void => {
              dismissHarmonyKeyboard(this.getUIContext());
              this.store.quoteScopedTerminalIntoComposer(this.screen, this.tab.cwd ?? '');
            })

          Button($r('app.string.terminal_new_shell'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .accessibilityText($r('app.string.terminal_spawn_a11y'))
            .onClick((): void => {
              const targetSlot = this.activeSlot;
              this.store.startScopedTerminal(
                this.tab.hostId,
                this.tab.cwd ?? '~',
                this.gridCols,
                this.gridRows,
                targetSlot
              );
            })

          if (this.isCompactLandscape && this.terminalChips.length > 0) {
            Divider()
              .vertical(true)
              .height(18)
              .color(ORBIT_COLOR.hairline)
              .margin({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })

            ForEach(
              this.terminalChips,
              (chip: OrbitScopedTerminalChipProjection): void => {
                this.renderPtyChip({ chip: chip })
              },
              (chip: OrbitScopedTerminalChipProjection): string => chip.compactKey
            )
          }
        }
        .alignItems(VerticalAlign.Center)
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: this.isCompactLandscape ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM
        })
      }
      .align(Alignment.Start)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')

      // Attached / available PTY pills with distinct titles & confirm-before-kill (BUG-011)
      if (!this.isCompactLandscape && this.terminalChips.length > 0) {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            ForEach(
              this.terminalChips,
              (chip: OrbitScopedTerminalChipProjection): void => {
                this.renderPtyChip({ chip: chip })
              },
              (chip: OrbitScopedTerminalChipProjection): string => chip.portraitKey
            )
          }
          .alignItems(VerticalAlign.Center)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
      }

      // Styled ANSI Terminal Canvas with real scrollback, auto-scroll, and jump-to-bottom pill (BUG-012)
      Stack({ alignContent: Alignment.BottomEnd }) {
        if (this.renderedRows.length === 0) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Blank()
            Text($r('app.string.terminal_no_buffer'))
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
            Button($r('app.string.terminal_spawn_shell'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 6, bottom: 6 })
              .onClick((): void => {
                const targetSlot = this.activeSlot;
                this.store.startScopedTerminal(
                  this.tab.hostId,
                  this.tab.cwd ?? '~',
                  this.gridCols,
                  this.gridRows,
                  targetSlot
                );
              })
            Blank()
          }
          .width('100%')
          .height('100%')
          .alignItems(HorizontalAlign.Center)
        } else {
          List({ space: 0, scroller: this.terminalScroller }) {
            Repeat<OrbitScopedTerminalRenderRow>(this.renderedRows)
              .each((ri: RepeatItem<OrbitScopedTerminalRenderRow>): void => {
                ListItem() {
                  Text() {
                    ForEach(
                      ri.item.spans,
                      (sp: OrbitScopedTerminalRenderSpan): void => {
                        if (sp.bgColor !== null) {
                          Span(sp.text)
                            .font(orbitSpanMonoFont(sp.bold ? FontWeight.Bold : FontWeight.Normal))
                            .fontColor(sp.fgColor)
                            .textBackgroundStyle({ color: sp.bgColor, radius: 0 })
                            .decoration({
                              type: sp.underline ? TextDecorationType.Underline : TextDecorationType.None,
                              color: sp.fgColor
                            })
                        } else {
                          Span(sp.text)
                            .font(orbitSpanMonoFont(sp.bold ? FontWeight.Bold : FontWeight.Normal))
                            .fontColor(sp.fgColor)
                            .decoration({
                              type: sp.underline ? TextDecorationType.Underline : TextDecorationType.None,
                              color: sp.fgColor
                            })
                        }
                      },
                      (sp: OrbitScopedTerminalRenderSpan): string => sp.renderKey
                    )
                  }
                  .fontFamily(OrbitTokens.FAMILY_MONO)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .copyOption(CopyOptions.LocalDevice)
                  .width('100%')
                }
              })
              .key((r: OrbitScopedTerminalRenderRow): string => r.rowKey)
              .virtualScroll({ totalCount: this.renderedRows.length })
          }
          .width('100%')
          .height('100%')
          .cachedCount(10)
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          .onWillScroll(
            (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
              if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
                dismissHarmonyKeyboard(this.getUIContext());
              }
            }
          )
          .onScrollIndex((_first: number, last: number): void => {
            const total = this.renderedRows.length;
            this.isTerminalScrolledUp = total > 0 && last < total - 3;
          })
          .onAppear((): void => {
            this.scheduleTerminalAutoScroll();
          })

          if (this.isTerminalScrolledUp) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                SymbolGlyph($r('sys.symbol.arrow_down'))
                  .fontSize(13)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.onAccent])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text($r('app.string.terminal_jump_bottom'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.onAccent, FontWeight.Medium))
              }
              .alignItems(VerticalAlign.Center)
            }
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .margin({ right: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
            .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
            .shadow(ShadowStyle.OUTER_DEFAULT_SM)
            .transition(resolveJumpBottomTransition(this.store.shellStore.reducedMotion))
            .onClick((): void => {
              this.isTerminalScrolledUp = false;
              this.store.triggerHapticPreset('selection');
              const total = this.renderedRows.length;
              if (total > 0) {
                try {
                  this.terminalScroller.scrollToIndex(total - 1, false, ScrollAlign.END);
                  this.terminalScroller.scrollEdge(Edge.Bottom);
                } catch (_err) {
                  // Ignore transient scroller lifecycle errors.
                }
                this.scheduleTerminalAutoScroll();
              }
            })
          }
        }
      }
      .width('100%')
      .layoutWeight(1)
      .padding(OrbitTokens.SPACE_SM)
      .backgroundColor(ORBIT_COLOR.terminalBg)
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        const w = Number(newArea.width);
        const h = Number(newArea.height);
        if (w > 120 && h > 64) {
          const cols = Math.max(24, Math.floor((w - 16) / 7.4));
          const rows = Math.max(8, Math.floor((h - 16) / 16.8));
          this.gridCols = cols;
          this.gridRows = rows;
          this.store.resizeScopedTerminalIfChanged(this.tab.hostId, this.activeSlot, cols, rows);
        }
      })

      // Compact VT100 Accessory Keybar with >= 40vp hit targets and right-edge scroll fade (BUG-022 / BUG-024)
      Stack({ alignContent: Alignment.End }) {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            ForEach(
              SCOPED_TERMINAL_KEYBAR,
              (keyItem: DevKeyItem): void => {
                Button(keyItem.label)
                  .attributeModifier(
                    orbitButtonMeta(
                      (keyItem.id === 'ctrl' && this.ctrlSticky) || (keyItem.id === 'alt' && this.altSticky)
                        ? ORBIT_COLOR.onAccent
                        : ORBIT_COLOR.fgPrimary,
                      (keyItem.id === 'ctrl' && this.ctrlSticky) || (keyItem.id === 'alt' && this.altSticky)
                        ? ORBIT_COLOR.accentPrimaryFill
                        : ORBIT_COLOR.listCard
                    )
                  )
                  .fontFamily(OrbitTokens.FAMILY_MONO)
                  .constraintSize({ minWidth: OrbitTokens.HIT_COMPACT, minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .border({
                    width: (keyItem.id === 'ctrl' && this.ctrlSticky) || (keyItem.id === 'alt' && this.altSticky)
                      ? 1
                      : OrbitTokens.HAIRLINE,
                    color: (keyItem.id === 'ctrl' && this.ctrlSticky) || (keyItem.id === 'alt' && this.altSticky)
                      ? ORBIT_COLOR.borderStrong
                      : ORBIT_COLOR.hairline
                  })
                  .animation(OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.store.shellStore.reducedMotion))
                  .accessibilitySelected(
                    keyItem.isModifier &&
                      ((keyItem.id === 'ctrl' && this.ctrlSticky) || (keyItem.id === 'alt' && this.altSticky))
                  )
                  .accessibilityText(keyItem.a11yLabel)
                  .onClick((): void => {
                    this.handleDevKeyTap(keyItem);
                  })
              },
              (keyItem: DevKeyItem): string => keyItem.id
            )
          }
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_XL })
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')

        Row()
          .width(20)
          .height(OrbitTokens.HIT_COMPACT)
          .hitTestBehavior(HitTestMode.None)
          .linearGradient({
            direction: GradientDirection.Left,
            colors: [
              [ORBIT_COLOR.canvas, 0.0],
              [ORBIT_COLOR.canvasTransparent, 1.0]
            ]
          })
      }
      .width('100%')

      // Input Bar (persistent armed modifier indicator + Raw keystroke forwarding vs Line submission)
      Row({ space: OrbitTokens.SPACE_XS }) {
        if (this.ctrlSticky || this.altSticky) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_XS }) {
              Text(this.armedModifierLabel())
                .attributeModifier(orbitTextMono(ORBIT_COLOR.onAccent, FontWeight.Medium))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .maxLines(1)
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(10)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.onAccent])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
          .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
          .border({ width: 1, color: ORBIT_COLOR.borderStrong })
          .flexShrink(0)
          .accessibilitySelected(true)
          .accessibilityText(this.armedModifierLabel())
          .transition(resolveModifierChipTransition(this.store.shellStore.reducedMotion))
          .onClick((): void => {
            this.disarmStickyModifiers();
          })
        }

        TextInput({ placeholder: this.inputPlaceholder(), text: this.lineInput })
          .attributeModifier(this.terminalInputMod)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .layoutWeight(1)
          .onFocus((): void => {
            this.store.shellStore.setTerminalFocused(true);
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur((): void => {
            this.store.shellStore.setTerminalFocused(false);
            this.store.shellStore.setTextInputFocused(false);
          })
          .onWillInsert((info: InsertValue): boolean => {
            return this.handleWillInsert(info);
          })
          .onKeyEvent((event: KeyEvent): void => {
            this.handleRawHardwareKey(event);
          })
          .onChange((val: string): void => {
            if (!this.rawMode) {
              this.lineInput = val;
              this.store.setTerminalLineInputDraft(
                this.slotStateKeyFor(this.currentTargetKey(), this.activeSlot),
                val
              );
            } else if (val.length > 0) {
              this.lineInput = '';
            }
          })
          .enterKeyType(EnterKeyType.Send)
          .onSubmit((): void => {
            this.submitCommand();
          })

        Button($r('app.string.action_send'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
          .accessibilityText($r('app.string.terminal_send_input_a11y'))
          .onClick((): void => {
            this.submitCommand();
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_MICRO,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_SM
          : Math.max(OrbitTokens.SPACE_SM, this.store.safeBottomVp)
      })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}

/**
 * Scoped Workspace Board & Sibling Peers tab (`kind === 'board'`).
 * - P0-3: Stores drafts strictly per `(hostId, workspaceId)`, verifies edit-origin target matches
 *   current target before writing, and disables all write/spawn actions when no workspace matches
 *   the tab's cwd/agent (NEVER falling back to the host's first workspace).
 * - P1-6: Clicking a child-peer routes through `store.openPeerPanelTab` so child-peers obey
 *   "root scope + subagent tab".
 * - P1-8: Restores Copy BOARD.md, Spawn Peer form, and Recent Activity (`boardData.events`).
 */
@ComponentV2
export struct OrbitScopedBoardTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private subTab: string = 'board'; // 'board' | 'peers'
  @Local private editing: boolean = false;
  @Local private savingBoard: boolean = false;
  @Local private editingTargetKey: string = '';
  @Local private editBaseRevision: number = 0;
  @Local private boardDraft: string = '';
  @Local private boardData: OrbitScopedBoardData | null = null;
  @Local private parsedBoardBlocks: RichBlockDto[] = [];
  @Local private hasBoardContent: boolean = false;
  @Local private peerRows: OrbitScopedPeerRowProjection[] = [];
  @Local private conflictRows: OrbitScopedBoardConflictProjection[] = [];
  @Local private eventRows: OrbitScopedBoardEventProjection[] = [];
  @Local private casConflictRevision: number = 0;
  @Local private casConflictRemoteContent: string = '';
  @Local private showCasConflictDialog: boolean = false;
  @Local private peerHandleDraft: string = '';
  @Local private peerPromptDraft: string = '';
  @Local private boardCopiedFeedback: boolean = false;
  @Local private boardCopiedSymbolTrigger: number = 0;

  private lastTabIdentity: string = '';
  private lastPeerProjectionSig: string = '';
  private lastEventProjectionSig: string = '';
  private lastParsedBoardContent: string = '';
  private hasLastParsedBoardContent: boolean = false;
  private boardCopiedTimerId: number = -1;
  private boardSaveSeq: number = 0;
  private disposed: boolean = false;
  private readonly peerHandleInputMod: OrbitInputModifier = orbitInputSubhead(
    ORBIT_COLOR.fgPrimary,
    ORBIT_COLOR.fgMuted,
    ORBIT_COLOR.recessed
  );
  // Retained as @Local because ArkUI V2 @Monitor requires decorated path roots for store/fleetStore.
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  private get isRunningInCompactSheet(): boolean {
    if (this.compactSheetMode) {
      return true;
    }
    const shell = this.store.shellStore;
    return shell.breakpoint === 'sm' || !shell.resolveLayout(this.store.sidePanelStore.isOpen).sidePanelInline;
  }

  private tabIdentityKey(): string {
    const ws = this.tab.workspaceId !== undefined && this.tab.workspaceId !== null ? this.tab.workspaceId : '';
    const cwd = this.tab.cwd !== null ? this.tab.cwd : '';
    const ag = this.tab.agentId !== null ? this.tab.agentId : '';
    return encodeSidePanelKeyTuple(['board_tab', this.scopeKey, this.tab.tabId, this.tab.hostId, ws, cwd, ag]);
  }

  @Computed
  get isHostDetailLoading(): boolean {
    const host = this.tab.hostId.trim();
    return host.length > 0 && this.store.getScopedHostDetail(host) === null;
  }

  @Computed
  get hasVerifiedWorkspace(): boolean {
    return (
      this.boardData !== null &&
      this.boardData.workspaceVerified &&
      this.boardData.workspaceId.trim().length > 0
    );
  }

  @Computed
  get isSnapshotLoading(): boolean {
    return this.hasVerifiedWorkspace && this.boardData !== null && !this.boardData.snapshotLoaded;
  }

  @Computed
  get canEditBoard(): boolean {
    return this.hasVerifiedWorkspace && this.boardData !== null && this.boardData.snapshotLoaded;
  }

  @Computed
  get boardCasSupported(): boolean {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      // Keep reactive dependency on host capability updates
    }
    return this.store.isHostBoardCasSupported(this.tab.hostId);
  }

  private currentWorkspaceTargetKey(): string {
    if (!this.canEditBoard || this.boardData === null) {
      return '';
    }
    const wsId = this.boardData.workspaceId.trim();
    const hostId = this.tab.hostId.trim();
    if (hostId.length === 0 || wsId.length === 0) {
      return '';
    }
    return encodeSidePanelKeyTuple(['board_ws', hostId, wsId]);
  }

  private boardAutoRevalidate: OrbitAutoRevalidateController | null = null;

  private ensureBoardAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.boardAutoRevalidate === null) {
      this.boardAutoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `scoped_board:${this.tabIdentityKey()}`,
        focusCooldownMs: 10_000,
        pollIntervalMs: 20_000,
        shouldSkip: (): boolean => this.disposed || this.editing,
        onRevalidate: async (): Promise<void> => {
          this.reloadBoard(false);
        }
      });
    }
    return this.boardAutoRevalidate;
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastTabIdentity = this.tabIdentityKey();
    if (this.tab.hostId.trim().length > 0) {
      this.store.ensureScopedHostDetailAsync(this.tab.hostId);
    }
    this.ensureBoardAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.boardAutoRevalidate?.dispose();
    this.boardAutoRevalidate = null;
    // R2-P1-1: Persist unfinished draft (content + original baseRevision) in Store so it
    // survives full component unmount/remount across side-panel tab switches.
    if (this.editing && this.editingTargetKey.length > 0) {
      this.store.setWorkspaceBoardDraft(this.editingTargetKey, this.boardDraft, this.editBaseRevision);
    }
    this.store.shellStore.setTextInputFocused(false);
    if (this.boardCopiedTimerId !== -1) {
      clearTimeout(this.boardCopiedTimerId);
      this.boardCopiedTimerId = -1;
    }
    this.disposed = true;
    this.boardSaveSeq += 1;
  }

  @Monitor('tab', 'scopeKey', 'store.panelDataRevision', 'fleetStore.hostDetailRevision')
  onBoardChanged(_mon: IMonitor): void {
    const nextIdentity = this.tabIdentityKey();
    if (nextIdentity !== this.lastTabIdentity) {
      // Persist unfinished draft WITH its original baseRevision strictly under its verified workspace key (P0-1 / R2-P1-1).
      if (this.editing && this.editingTargetKey.length > 0) {
        this.store.setWorkspaceBoardDraft(this.editingTargetKey, this.boardDraft, this.editBaseRevision);
      }
      this.lastTabIdentity = nextIdentity;
      this.boardSaveSeq += 1;
      this.savingBoard = false;
      this.editing = false;
      this.editingTargetKey = '';
      this.editBaseRevision = 0;
      this.boardDraft = '';
      this.casConflictRevision = 0;
      this.casConflictRemoteContent = '';
      this.showCasConflictDialog = false;
      this.peerHandleDraft = '';
      this.peerPromptDraft = '';
      this.boardCopiedFeedback = false;
      if (this.boardCopiedTimerId !== -1) {
        clearTimeout(this.boardCopiedTimerId);
        this.boardCopiedTimerId = -1;
      }
      this.boardData = null;
      this.parsedBoardBlocks = [];
      this.hasBoardContent = false;
      this.lastParsedBoardContent = '';
      this.hasLastParsedBoardContent = false;
      this.peerRows = [];
      this.lastPeerProjectionSig = '';
      this.conflictRows = [];
      this.eventRows = [];
      this.lastEventProjectionSig = '';
      if (this.tab.hostId.trim().length > 0) {
        this.store.ensureScopedHostDetailAsync(this.tab.hostId);
      }
      this.reloadBoard(true);
      return;
    }
    const prevVerified = this.hasVerifiedWorkspace;
    const prevSnapshotLoaded = this.boardData !== null && this.boardData.snapshotLoaded;
    this.reloadBoard(false);
    // Once host detail hydrates and verifies a workspace whose snapshot is not yet cached, fetch it automatically.
    if (!prevVerified && this.hasVerifiedWorkspace && !prevSnapshotLoaded && !this.canEditBoard) {
      this.reloadBoard(true);
    }
    // If verified workspace or loaded snapshot disappeared/changed underneath an active editor,
    // preserve the draft in Store before dropping out of edit mode cleanly.
    if (this.editing && (!this.canEditBoard || this.editingTargetKey !== this.currentWorkspaceTargetKey())) {
      if (this.editingTargetKey.length > 0) {
        this.store.setWorkspaceBoardDraft(this.editingTargetKey, this.boardDraft, this.editBaseRevision);
      }
      this.editing = false;
      this.editingTargetKey = '';
    }
  }

  private rebuildPeerRowsIfChanged(): void {
    const peers = this.boardData !== null ? this.boardData.peers : [];
    const hostId = this.tab.hostId.trim();
    const detailRev = this.fleetStore.hostDetailRevision;
    let sig = `${hostId}|${detailRev}|${peers.length}`;
    for (let i = 0; i < peers.length; i++) {
      const p = peers[i];
      const rawAliases = p.labels !== undefined && p.labels !== null ? (p.labels['orbit.handle_aliases'] ?? '') : '';
      sig += `|${p.agent_id}:${p.latest_seq}:${p.status}:${p.handle ?? ''}:${p.title}:${rawAliases}`;
    }
    if (sig === this.lastPeerProjectionSig) {
      return;
    }
    this.lastPeerProjectionSig = sig;
    const detail = this.store.getScopedHostDetail(hostId);
    const catalogs = detail !== null ? detail.provider_catalogs : [];
    const projected: OrbitScopedPeerRowProjection[] = [];
    for (let i = 0; i < peers.length; i++) {
      const peer = peers[i];
      const aliasesMeta = this.resolvePeerAliasesMeta(peer);
      projected.push({
        peer: peer,
        title: this.resolvePeerTitle(peer),
        status: mapAgentCardToListStatus(peer),
        modelLabel: resolveCompactAgentModelLabel(peer, catalogs),
        effortLabel: resolveAgentEffortDisplay(peer),
        agentLabel: resolveAgentFallbackLabel(peer),
        aliasesMeta: aliasesMeta,
        stableKey: `sbp_${hostId}_${peer.agent_id}_${peer.latest_seq}_${peer.handle ?? ''}_${aliasesMeta}`
      });
    }
    this.peerRows = projected;
  }

  private syncParsedBoardContent(): void {
    if (this.boardData === null) {
      if (this.hasLastParsedBoardContent || this.parsedBoardBlocks.length > 0 || this.hasBoardContent) {
        this.parsedBoardBlocks = [];
        this.hasBoardContent = false;
        this.lastParsedBoardContent = '';
        this.hasLastParsedBoardContent = false;
      }
      return;
    }
    const raw = this.boardData.content;
    if (this.hasLastParsedBoardContent && raw === this.lastParsedBoardContent) {
      return;
    }
    this.lastParsedBoardContent = raw;
    this.hasLastParsedBoardContent = true;
    const nonEmpty = raw.trim().length > 0;
    this.hasBoardContent = nonEmpty;
    this.parsedBoardBlocks = nonEmpty ? this.store.parseMarkdownBlocksForPreview(raw) : [];
  }

  private rebuildEventRowsIfChanged(): void {
    const wsId = this.boardData !== null ? this.boardData.workspaceId : '';
    const events: WorkspaceEventRecordDto[] = this.boardData !== null ? this.boardData.events : [];
    const peers: AgentCardDto[] = this.boardData !== null ? this.boardData.peers : [];
    const allIdle = peers.every(
      (ag: AgentCardDto): boolean => !ag.is_running && !ag.is_awaiting_permission && ag.has_pending_async_work !== true
    );
    const rootCwd = this.boardData !== null && this.boardData.workspace !== null
      ? this.boardData.workspace.cwd
      : (this.tab.cwd ?? '');
    const timeBucket = Math.floor(Date.now() / 30000);
    let sig = `${wsId}|${timeBucket}|${events.length}|${allIdle ? 1 : 0}`;
    for (let i = 0; i < events.length; i++) {
      const ev = events[i];
      sig += `|${ev.seq}:${ev.kind}:${ev.created_at}:${ev.agent_handle ?? ''}:${ev.summary.length}`;
    }
    if (sig === this.lastEventProjectionSig) {
      return;
    }
    this.lastEventProjectionSig = sig;
    const activeConflicts = computeActiveWorkspaceConflicts(events, 0, Date.now(), allIdle);
    const projectedConflicts: OrbitScopedBoardConflictProjection[] = [];
    const maxConflicts = Math.min(activeConflicts.length, 5);
    for (let i = 0; i < maxConflicts; i++) {
      const ev = activeConflicts[i];
      const rawFile = ev.file_path !== undefined && ev.file_path !== null && ev.file_path.trim().length > 0
        ? ev.file_path
        : null;
      projectedConflicts.push({
        stableKey: `sb_cf_${wsId}_${ev.seq}`,
        summary: ev.summary,
        fileLabel: rawFile !== null ? shortConflictFileLabel(rawFile, rootCwd) : '',
        rawFilePath: rawFile
      });
    }
    this.conflictRows = projectedConflicts;
    const projected: OrbitScopedBoardEventProjection[] = [];
    for (let i = 0; i < events.length; i++) {
      const ev = events[i];
      const handlePrefix = ev.agent_handle !== undefined && ev.agent_handle !== null
        ? `@${ev.agent_handle} · `
        : '';
      projected.push({
        stableKey: `sb_ev_${wsId}_${ev.seq}`,
        summary: ev.summary,
        metaLine: `${handlePrefix}${formatCompactRelativeTime(ev.created_at)}`
      });
    }
    this.eventRows = projected;
  }

  private reloadBoard(triggerRemote: boolean): void {
    if (this.tab.hostId.trim().length === 0) {
      this.boardData = null;
      this.parsedBoardBlocks = [];
      this.hasBoardContent = false;
      this.lastParsedBoardContent = '';
      this.hasLastParsedBoardContent = false;
      this.peerRows = [];
      this.lastPeerProjectionSig = '';
      this.conflictRows = [];
      this.eventRows = [];
      this.lastEventProjectionSig = '';
      return;
    }
    const wsId = (this.tab.workspaceId !== undefined && this.tab.workspaceId !== null)
      ? this.tab.workspaceId
      : '';
    this.boardData = this.store.loadScopedWorkspaceBoard(
      this.tab.hostId,
      this.tab.cwd ?? '',
      wsId,
      this.tab.agentId,
      triggerRemote
    );
    this.syncParsedBoardContent();
    this.rebuildPeerRowsIfChanged();
    this.rebuildEventRowsIfChanged();
  }

  private copyBoardContent(): void {
    if (this.boardData === null || this.boardData.content.length === 0) {
      return;
    }
    if (writeClipboardText(this.boardData.content)) {
      this.store.showToastResource($r('app.string.toast_copied_clipboard'), false);
      this.store.triggerHapticPreset('selection');
      this.boardCopiedFeedback = true;
      this.boardCopiedSymbolTrigger += 1;
      if (this.boardCopiedTimerId !== -1) {
        clearTimeout(this.boardCopiedTimerId);
      }
      this.boardCopiedTimerId = setTimeout((): void => {
        this.boardCopiedTimerId = -1;
        if (!this.disposed) {
          this.boardCopiedFeedback = false;
          this.boardCopiedSymbolTrigger += 1;
        }
      }, 1500);
    } else {
      this.store.showToastResource($r('app.string.toast_copy_failed'), true);
      this.store.triggerHapticPreset('warning');
    }
  }

  private beginEditing(): void {
    const targetKey = this.currentWorkspaceTargetKey();
    if (!this.canEditBoard || targetKey.length === 0 || this.boardData === null) {
      return;
    }
    const savedDraft = this.store.getWorkspaceBoardDraft(targetKey);
    if (savedDraft !== null) {
      // Preserve the draft's original baseRevision so remote updates made while away trigger CAS conflict (P0-1 / R2-P1-1).
      this.boardDraft = savedDraft.content;
      this.editBaseRevision = savedDraft.baseRevision;
    } else {
      this.boardDraft = this.boardData.content;
      this.editBaseRevision = this.boardData.revision;
    }
    this.editingTargetKey = targetKey;
    this.casConflictRevision = 0;
    this.casConflictRemoteContent = '';
    this.showCasConflictDialog = false;
    this.editing = true;
    this.store.sidePanelBoardDirty = this.boardDraft !== this.boardData.content;
    this.store.triggerHapticPreset('selection');
  }

  private async saveBoard(forceOverwrite: boolean = false): Promise<void> {
    const targetKey = this.currentWorkspaceTargetKey();
    if (
      !this.editing ||
      this.savingBoard ||
      !this.canEditBoard ||
      this.boardData === null ||
      targetKey.length === 0 ||
      this.editingTargetKey !== targetKey
    ) {
      return;
    }
    if (!forceOverwrite && !this.boardCasSupported) {
      this.store.showToastResource($r('app.string.board_cas_unsupported_toast'), true);
      this.store.triggerHapticPreset('warning');
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.boardSaveSeq += 1;
    const saveSeq = this.boardSaveSeq;
    const originIdentity = this.tabIdentityKey();
    const originHost = this.tab.hostId;
    const originWs = this.boardData.workspaceId;
    const originCwd = this.tab.cwd ?? '';
    const originAgentId = this.tab.agentId;
    const draftToSave = this.boardDraft;
    const baseRev = this.editBaseRevision;
    this.savingBoard = true;
    const res: OrbitScopedBoardSaveOutcome = await this.store.saveScopedWorkspaceBoardWithCas(
      originHost,
      originWs,
      draftToSave,
      baseRev,
      forceOverwrite,
      originCwd,
      originAgentId
    );
    if (this.disposed || saveSeq !== this.boardSaveSeq) {
      return;
    }
    // R2-P1-1: ALWAYS clear savingBoard for the active saveSeq BEFORE checking transient
    // snapshotLoaded/targetKey state so a brief snapshot flicker during save can NEVER deadlock UI.
    this.savingBoard = false;
    if (res.ok) {
      this.store.clearWorkspaceBoardDraft(targetKey);
    }
    if (
      originIdentity !== this.tabIdentityKey() ||
      targetKey !== this.currentWorkspaceTargetKey()
    ) {
      return;
    }
    if (res.conflict) {
      this.casConflictRevision = res.currentRevision;
      this.casConflictRemoteContent = res.currentContent;
      this.showCasConflictDialog = true;
      this.store.showToastResource(
        $r('app.string.board_cas_conflict_body', res.currentRevision, baseRev),
        true
      );
      this.store.triggerHapticPreset('warning');
      return;
    }
    if (res.ok) {
      this.editing = false;
      this.editingTargetKey = '';
      this.editBaseRevision = 0;
      this.casConflictRevision = 0;
      this.casConflictRemoteContent = '';
      this.showCasConflictDialog = false;
      this.store.sidePanelBoardDirty = false;
      this.store.showToastResource($r('app.string.board_saved_toast'), false);
      this.store.triggerHapticPreset('success');
      this.reloadBoard(false);
      return;
    }
    if (res.errorCode === 'cas_unsupported') {
      this.store.showToastResource($r('app.string.board_cas_unsupported_toast'), true);
    } else if (res.errorCode === 'snapshot_not_loaded') {
      this.store.showToastResource($r('app.string.board_snapshot_not_loaded'), true);
    } else if (res.errorCode === 'unbound') {
      this.store.showToastResource($r('app.string.board_workspace_unbound'), true);
    } else if (res.errorCode === 'loading') {
      this.store.showToastResource($r('app.string.board_workspace_loading'), true);
    } else if (res.errorCode === 'changed') {
      this.store.showToastResource($r('app.string.board_workspace_changed'), true);
    } else {
      this.store.showToastResource(
        res.errorMessage.length > 0
          ? $r('app.string.board_save_failed_detail', res.errorMessage)
          : $r('app.string.board_save_failed'),
        true,
        res.errorMessage
      );
    }
    this.store.triggerHapticPreset('warning');
  }

  private resolveCasReloadAndMerge(): void {
    const merged = mergeBoardCasDraft(this.casConflictRemoteContent, this.boardDraft);
    this.boardDraft = merged;
    this.editBaseRevision = this.casConflictRevision;
    if (this.editingTargetKey.length > 0) {
      this.store.setWorkspaceBoardDraft(this.editingTargetKey, merged, this.casConflictRevision);
    }
    this.showCasConflictDialog = false;
    this.store.triggerHapticPreset('selection');
  }

  private resolvePeerTitle(peer: AgentCardDto): string {
    const cleanTitle = peer.title.trim();
    if (cleanTitle.length > 0) {
      return cleanTitle;
    }
    const cleanHandle = (peer.handle ?? '').trim().replace(/^@+/, '');
    if (cleanHandle.length > 0) {
      return `@${cleanHandle}`;
    }
    return peer.provider_label;
  }

  private resolvePeerAliasesMeta(peer: AgentCardDto): string {
    const aliases = parsePeerHandleAliases(peer);
    if (aliases.length === 0) {
      return '';
    }
    const tagged: string[] = [];
    for (let i = 0; i < aliases.length; i++) {
      tagged.push(`@${aliases[i]}`);
    }
    const template = this.store.resolveResourceText($r('app.string.board_peer_aliases'), 'aka %s');
    return template.replace('%s', tagged.join(', '));
  }

  private submitSpawnPeer(): void {
    if (!this.hasVerifiedWorkspace || this.boardData === null) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    const ok = this.store.spawnScopedWorkspacePeer(
      this.tab.hostId,
      this.boardData.workspaceId,
      this.tab.cwd ?? '',
      this.peerHandleDraft,
      this.peerPromptDraft
    );
    if (ok) {
      this.peerHandleDraft = '';
      this.peerPromptDraft = '';
      this.reloadBoard(true);
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      // Row 1: Sub-tab switcher (horizontally scrollable safety net at 1.45x) + pinned Refresh circle
      Row({ space: OrbitTokens.SPACE_XS }) {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            Button('BOARD.md', { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(
                  this.subTab === 'board' ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgSecondary,
                  this.subTab === 'board' ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.subtleSurface
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
              .accessibilitySelected(this.subTab === 'board')
              .onClick((): void => {
                if (this.subTab !== 'board') {
                  this.subTab = 'board';
                  this.store.triggerHapticPreset('selection');
                }
              })

            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Text($r('app.string.board_peers_tab_count', this.boardData?.peers.length ?? 0))
                .attributeModifier(
                  orbitTextMeta(
                    this.subTab === 'peers' ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgSecondary,
                    FontWeight.Medium
                  )
                )
                .fontFeature('"tnum" 1')
                .maxLines(1)
            }
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .backgroundColor(
              this.subTab === 'peers' ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.subtleSurface
            )
            .accessibilitySelected(this.subTab === 'peers')
            .onClick((): void => {
              if (this.subTab !== 'peers') {
                this.subTab = 'peers';
                this.store.triggerHapticPreset('selection');
              }
            })
          }
          .alignItems(VerticalAlign.Center)
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      // Row 2: Single restrained status strip + non-clipping action cluster (reachable at 360vp up to 1.45x)
      if (this.hasVerifiedWorkspace && this.boardData !== null && (this.subTab === 'board' || !this.editing)) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          if (this.subTab === 'board' && this.canEditBoard && this.editing) {
            Row({ space: 6 }) {
              Text($r('app.string.board_revision_badge', this.editBaseRevision))
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ minWidth: 0 })
                .flexShrink(1)
              if (this.boardDraft !== this.boardData.content) {
                Row()
                  .width(OrbitTokens.DOT_SIZE)
                  .height(OrbitTokens.DOT_SIZE)
                  .borderRadius(OrbitTokens.DOT_SIZE / 2)
                  .backgroundColor(ORBIT_COLOR.statusWarning)
                  .flexShrink(0)
              }
            }
            .layoutWeight(1)
            .constraintSize({ minWidth: 0 })
            .justifyContent(FlexAlign.Start)
            .alignItems(VerticalAlign.Center)
            .clip(true)

            Row({ space: OrbitTokens.SPACE_XS }) {
              Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .onClick((): void => {
                  dismissHarmonyKeyboard(this.getUIContext());
                  if (this.editingTargetKey.length > 0) {
                    this.store.clearWorkspaceBoardDraft(this.editingTargetKey);
                  }
                  this.editing = false;
                  this.editingTargetKey = '';
                  this.showCasConflictDialog = false;
                  this.store.sidePanelBoardDirty = false;
                  this.store.triggerHapticPreset('selection');
                })

              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Row({ space: 6 }) {
                  if (this.savingBoard) {
                    OrbitSpinner({
                      spinnerSize: 13,
                      tone: 'onAccent'
                    })
                  }
                  Text($r('app.string.action_save'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.onAccent, FontWeight.Medium))
                    .maxLines(1)
                }
                .alignItems(VerticalAlign.Center)
              }
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
              .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
              .opacity(this.savingBoard ? 0.85 : (this.boardCasSupported ? 1 : 0.4))
              .enabled(!this.savingBoard && this.boardCasSupported)
              .onClick((): void => {
                void this.saveBoard(false);
              })
            }
            .flexShrink(0)
            .alignItems(VerticalAlign.Center)
          } else {
            Text(
              this.boardData.revision > 0
                ? $r(
                  'app.string.board_revision_header',
                  this.boardData.revision,
                  this.boardData.updatedBy.length > 0 ? ` · ${this.boardData.updatedBy}` : ''
                )
                : (this.boardData.workspace?.title ?? $r('app.string.board_shared_default_title'))
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            Row({ space: OrbitTokens.SPACE_XS }) {
              if (!this.editing) {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Text($r('app.string.board_dev_scripts'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: 112 })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .onClick((): void => {
                  if (this.boardData !== null) {
                    this.store.openWorkspaceScriptsSheet(
                      this.tab.hostId,
                      this.boardData.workspaceId,
                      this.boardData.workspace?.title ?? ''
                    );
                  }
                })
              }

              if (this.subTab === 'board' && this.canEditBoard) {
                if (this.boardData.content.length > 0) {
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    SymbolGlyph(
                      this.boardCopiedFeedback
                        ? $r('sys.symbol.checkmark')
                        : $r('sys.symbol.doc_text_on_doc_text')
                    )
                      .fontSize(16)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([
                        this.boardCopiedFeedback
                          ? ORBIT_COLOR.statusDirect
                          : ORBIT_COLOR.iconPrimary
                      ])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .symbolEffect(
                        new ReplaceSymbolEffect(EffectScope.WHOLE),
                        this.store.shellStore.reducedMotion ? 0 : this.boardCopiedSymbolTrigger
                      )
                  }
                  .width(OrbitTokens.HIT_COMPACT)
                  .height(OrbitTokens.HIT_COMPACT)
                  .padding(0)
                  .backgroundColor(
                    this.boardCopiedFeedback ? ORBIT_COLOR.statusDirectSoft : ORBIT_COLOR.subtleSurface
                  )
                  .accessibilityText($r('app.string.action_copy'))
                  .onClick((): void => {
                    this.copyBoardContent();
                  })
                }

                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  SymbolGlyph($r('sys.symbol.pencil_line'))
                    .fontSize(16)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([ORBIT_COLOR.iconPrimary])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                }
                .width(OrbitTokens.HIT_COMPACT)
                .height(OrbitTokens.HIT_COMPACT)
                .padding(0)
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .accessibilityText($r('app.string.action_edit'))
                .onClick((): void => {
                  this.beginEditing();
                })
              }
            }
            .flexShrink(0)
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .alignItems(VerticalAlign.Center)
      }

      if (!this.hasVerifiedWorkspace) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          if (this.isHostDetailLoading) {
            OrbitSpinner({
              spinnerSize: 18,
              tone: 'secondary'
            })
            Text($r('app.string.board_loading_metadata'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            Text($r('app.string.board_loading_metadata_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .textAlign(TextAlign.Center)
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          } else {
            SymbolGlyph($r('sys.symbol.doc_plaintext'))
              .fontSize(26)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.fgMuted])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            Text($r('app.string.board_unbound_title'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            Text($r('app.string.board_unbound_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .textAlign(TextAlign.Center)
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          }
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else if (this.subTab === 'board') {
        if (this.isSnapshotLoading) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Blank()
            OrbitSpinner({
              spinnerSize: 18,
              tone: 'secondary'
            })
            Text($r('app.string.board_loading_snapshot'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            Text($r('app.string.board_loading_snapshot_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .textAlign(TextAlign.Center)
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            Blank()
          }
          .width('100%')
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Center)
        } else if (this.editing) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            if (!this.boardCasSupported) {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Text($r('app.string.board_cas_unsupported_banner'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning, FontWeight.Medium))
                  .width('100%')
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Button($r('app.string.board_cas_force_overwrite'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.statusDanger))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .enabled(!this.savingBoard)
                    .onClick((): void => {
                      void this.saveBoard(true);
                    })
                }
                .width('100%')
              }
              .padding(OrbitTokens.SPACE_SM)
              .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .backgroundColor(ORBIT_COLOR.statusWarningSoft)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
            }

            if (this.showCasConflictDialog) {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Text($r('app.string.board_cas_conflict_title'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.statusDanger, FontWeight.Bold))
                  .width('100%')
                Text(
                  $r(
                    'app.string.board_cas_conflict_body',
                    this.casConflictRevision,
                    this.editBaseRevision
                  )
                )
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                  .fontFeature('"tnum" 1')
                  .width('100%')
                Flex({
                  wrap: FlexWrap.Wrap,
                  alignItems: ItemAlign.Center,
                  space: {
                    main: LengthMetrics.vp(OrbitTokens.SPACE_XS),
                    cross: LengthMetrics.vp(OrbitTokens.SPACE_XS)
                  }
                }) {
                  Button($r('app.string.board_cas_reload_merge'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.listCard))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .onClick((): void => {
                      this.resolveCasReloadAndMerge();
                    })
                  Button($r('app.string.board_cas_force_overwrite'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.statusDanger))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .enabled(!this.savingBoard)
                    .onClick((): void => {
                      void this.saveBoard(true);
                    })
                }
                .width('100%')
              }
              .padding(OrbitTokens.SPACE_SM)
              .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .backgroundColor(ORBIT_COLOR.statusDangerSoft)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
            }

            TextArea({ placeholder: $r('app.string.board_editor_placeholder'), text: this.boardDraft })
              .fontSize(OrbitTokens.FONT_META)
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .fontColor(ORBIT_COLOR.fgPrimary)
              .placeholderColor(ORBIT_COLOR.fgMuted)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              .padding(OrbitTokens.SPACE_MD)
              .margin({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                bottom: this.store.keyboardHeightVp > 0
                  ? OrbitTokens.SPACE_MD
                  : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
              })
              .layoutWeight(1)
              .enabled(!this.savingBoard)
              .onFocus((): void => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur((): void => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((val: string): void => {
                this.boardDraft = val;
                this.store.sidePanelBoardDirty = this.boardData !== null && val !== this.boardData.content;
                if (this.editingTargetKey.length > 0) {
                  this.store.setWorkspaceBoardDraft(this.editingTargetKey, val, this.editBaseRevision);
                }
              })
          }
          .width('100%')
          .layoutWeight(1)
        } else {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              if (this.boardData !== null && this.hasBoardContent) {
                RichMarkdownView({
                  blocks: this.parsedBoardBlocks,
                  fallbackText: this.boardData.content,
                  turnIndex: -1,
                  hostId: this.tab.hostId,
                  cwd: this.boardData.workspace?.cwd ?? (this.tab.cwd ?? ''),
                  inSheet: this.isRunningInCompactSheet
                })
              } else {
                Text($r('app.string.board_empty_notice'))
                  .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
                  .width('100%')
              }
            }
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_MD
                : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
            })
            .alignItems(HorizontalAlign.Start)
          }
          .align(Alignment.TopStart)
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        }
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          if (this.conflictRows.length > 0 && this.boardData !== null) {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text($r('app.string.board_conflictsTitle', this.conflictRows.length))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.statusWarning, FontWeight.Bold))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minWidth: 0 })
                    .layoutWeight(1)
                  Button(
                    this.conflictRows.length > 1
                      ? $r('app.string.board_resolveAllConflicts')
                      : $r('app.string.board_resolveConflictAction'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.statusWarning, ORBIT_COLOR.statusWarningSoft))
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minHeight: 28 })
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                    .flexShrink(0)
                    .onClick((): void => {
                      if (this.boardData !== null) {
                        this.store.resolveWorkspaceConflict(this.boardData.workspaceId, null, null, this.tab.hostId);
                        this.reloadBoard(true);
                      }
                    })
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)

                ForEach(
                  this.conflictRows,
                  (cf: OrbitScopedBoardConflictProjection): void => {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Column({ space: 2 }) {
                        Text(cf.summary)
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        if (cf.fileLabel.length > 0) {
                          Text(cf.fileLabel)
                            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                        }
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)

                      Button({ type: ButtonType.Circle, stateEffect: true }) {
                        SymbolGlyph($r('sys.symbol.checkmark'))
                          .fontSize(13)
                          .fontColor([ORBIT_COLOR.statusWarning])
                      }
                      .width(28)
                      .height(28)
                      .responseRegion({ x: -6, y: -6, width: 40, height: 40 })
                      .backgroundColor(ORBIT_COLOR.statusWarningSoft)
                      .flexShrink(0)
                      .accessibilityText($r('app.string.board_resolveConflictAction'))
                      .onClick((): void => {
                        if (this.boardData !== null) {
                          this.store.resolveWorkspaceConflict(
                            this.boardData.workspaceId,
                            cf.rawFilePath,
                            null,
                            this.tab.hostId
                          );
                          this.reloadBoard(true);
                        }
                      })
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Top)
                  },
                  (cf: OrbitScopedBoardConflictProjection): string => cf.stableKey
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .backgroundColor(ORBIT_COLOR.statusWarningSoft)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          }

          if (this.peerRows.length === 0) {
            ListItem() {
              Text($r('app.string.peers_empty_notice'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .padding(OrbitTokens.SPACE_MD)
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_MD)
            }
          } else {
            ForEach(
              this.peerRows,
              (row: OrbitScopedPeerRowProjection): void => {
                ListItem() {
                  OrbitAgentListItem({
                    variant: 'card',
                    leadingMode: 'avatar',
                    title: row.title,
                    status: row.status,
                    avatarSeedKey: row.peer.agent_id,
                    provider: row.peer.provider,
                    modelLabel: row.modelLabel,
                    effortLabel: row.effortLabel,
                    agentLabel: row.agentLabel,
                    secondaryMeta: row.aliasesMeta,
                    onItemClick: (): void => {
                      this.store.openPeerPanelTab(
                        this.tab.hostId,
                        row.peer,
                        this.tab.parentHostId ?? this.tab.hostId
                      );
                    }
                  })
                }
              },
              (row: OrbitScopedPeerRowProjection): string => row.stableKey
            )
          }

          // Spawn Workspace Peer form (P1-8) — concentric RADIUS_LG outer card with RADIUS_SM inner inputs
          ListItem() {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Text($r('app.string.peers_spawn_title'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Bold))

              TextInput({ placeholder: $r('app.string.peers_handle_placeholder'), text: this.peerHandleDraft })
                .attributeModifier(this.peerHandleInputMod)
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .width('100%')
                .onFocus((): void => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur((): void => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string): void => {
                  this.peerHandleDraft = val;
                })

              TextArea({ placeholder: $r('app.string.peers_prompt_placeholder'), text: this.peerPromptDraft })
                .fontSize(OrbitTokens.FONT_META)
                .fontColor(ORBIT_COLOR.fgPrimary)
                .placeholderColor(ORBIT_COLOR.fgMuted)
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                .backgroundColor(ORBIT_COLOR.recessed)
                .borderRadius(OrbitTokens.RADIUS_SM)
                .constraintSize({ minHeight: 56, maxHeight: 110 })
                .width('100%')
                .onFocus((): void => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur((): void => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string): void => {
                  this.peerPromptDraft = val;
                })

              Button($r('app.string.board_spawn_peer_action'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .enabled(this.peerPromptDraft.trim().length > 0)
                .onClick((): void => {
                  this.submitSpawnPeer();
                })
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
            .alignItems(HorizontalAlign.Start)
          }

          // Recent Workspace Events (P1-8)
          if (this.eventRows.length > 0) {
            ListItem() {
              OrbitSectionHeader({
                title: $r('app.string.board_recent_activity'),
                isFirst: true
              })
            }

            ForEach(
              this.eventRows,
              (ev: OrbitScopedBoardEventProjection): void => {
                ListItem() {
                  Column({ space: OrbitTokens.SPACE_MICRO }) {
                    Text(ev.summary)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(ev.metaLine)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_SM)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .alignItems(HorizontalAlign.Start)
                  .accessibilityGroup(true)
                }
              },
              (ev: OrbitScopedBoardEventProjection): string => ev.stableKey
            )
          }
        }
        .width('100%')
        .layoutWeight(1)
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          bottom: 0
        })
        .contentEndOffset(
          this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        )
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
