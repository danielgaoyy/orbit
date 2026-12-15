import { common } from '@kit.AbilityKit';
import { camera, cameraPicker } from '@kit.CameraKit';
import { picker } from '@kit.CoreFileKit';
import { KeyCode } from '@kit.InputKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import {
  ComposerAttachmentItem,
  HarmonyPlanShelfState,
  MentionCandidateDto,
  PromptBadgeDto,
  QueuedPromptItem,
  QuotedDiffSnippet,
  SessionPlanStepDto,
  SlashCommandDto,
  evaluatePlanShelfState,
  formatModeLabel,
  isHostConnectionOnline,
  normalizeModeSlug,
  slashCommandSymbol
} from '../../model/OrbitTypes';
import { FrozenAttachmentScope, OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitComposerStore } from '../../model/stores/OrbitComposerStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitStageStore } from '../../model/stores/OrbitStageStore';
import { orbitLogWarn } from '../../model/OrbitLogger';
import { OrbitGlyph, OrbitSymbolSource } from '../../theme/OrbitSymbolFont';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitCompactMenu,
  orbitComposerArea,
  orbitInteractiveRowBg,
  orbitMenuCustomItem,
  orbitNativeMenuOptions,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import {
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitMenuSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  resolveSelectedHost
} from '../common/OrbitCommonControls';
import {
  ActiveTurnSendBehavior,
  CaretTriggerMatch,
  ComposerCaretState,
  ComposerRightActionKind,
  createInitialComposerCaretState,
  detectActiveTriggerAtCaret,
  reconcileComposerCaretOnChange,
  reconcileComposerCaretOnSelection,
  resolveHarmonyComposerRightAction,
  resolveLocalizedSlashCommandDesc,
  shouldSubmitOnComposerEnterKey
} from './ComposerDispatchLogic';
import {
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import { ComposerGoalShelf } from './ComposerGoalShelf';
import {
  ModelPickerSheet,
  OrbitProviderBrandIcon,
  localizedShortEffortResource
} from './ModelPickerSheet';

const MENTION_RANK_DEBOUNCE_MS: number = 80;
const POST_SUBMIT_DOUBLE_TAP_COOLDOWN_MS: number = 500;
const INTERRUPT_PENDING_TIMEOUT_MS: number = 2500;
const DEFERRED_POPUP_AFTER_KEYBOARD_MS: number = 180;
const MAX_QUEUED_IMAGE_THUMBS: number = 3;
const MAX_QUEUED_OTHER_BADGES: number = 2;

class OmniRightActionA11yDescModifier implements AttributeModifier<ButtonAttribute> {
  private readonly showLongPressHint: boolean;
  private readonly showOfflineHint: boolean;

  constructor(showLongPressHint: boolean, showOfflineHint: boolean) {
    this.showLongPressHint = showLongPressHint;
    this.showOfflineHint = showOfflineHint;
  }

  applyNormalAttribute(instance: ButtonAttribute): void {
    if (this.showLongPressHint) {
      instance.accessibilityDescription($r('app.string.a11y_send_long_press_hint'));
    } else if (this.showOfflineHint) {
      instance.accessibilityDescription($r('app.string.composer_offline_label'));
    } else {
      instance.accessibilityDescription('');
    }
  }
}

interface QueuedImageThumbModel {
  key: string;
  label: string;
  localUri: string;
  overflowCount: number;
}

interface QueuedOtherBadgeModel {
  key: string;
  kind: string;
  label: string;
  icon: OrbitSymbolSource | null;
}

interface ComposerModelTriggerSnapshot {
  modelLabel: string;
  effortSlug: string;
  effortLabel: string;
  effortShortLabel: ResourceStr;
  hasEffort: boolean;
  pillLabel: string;
  supportsFastMode: boolean;
}

interface SlashCandidateRowModel {
  cmd: SlashCommandDto;
  cleanDescription: ResourceStr;
}

interface QueuedPromptRowModel {
  item: QueuedPromptItem;
  key: string;
  trimmedPrompt: string;
  imageTotalCount: number;
  imageThumbs: QueuedImageThumbModel[];
  otherBadges: QueuedOtherBadgeModel[];
  hiddenOtherCount: number;
}

export function resolveComposerOuterBottomPaddingVp(
  keyboardHeightVp: number,
  safeBottomVp: number
): number {
  return keyboardHeightVp > 0
    ? OrbitTokens.SPACE_SM
    : Math.max(OrbitTokens.SPACE_SM, safeBottomVp);
}

@ComponentV2
export struct OmniComposer {
  @Param effectiveKeyboardHeightVp: number = 0;
  @Event onComposerCardHeightChange: (heightVp: number) => void = (_heightVp: number): void => {};
  @Event onAutocompleteHeightChange: (heightVp: number) => void = (_heightVp: number): void => {};

  @Local dismissedTriggerToken: string = '';
  @Local planShelfExpanded: boolean = false;
  @Local private goalShelfExpanded: boolean = false;
  @Local private goalShelfCollapseSeq: number = 0;
  @Local private isTextAreaFocused: boolean = false;
  @Local private planShelfDismissedKey: string = '';
  @Local private planShelfAutoCollapsedKey: string = '';
  private lastPlanShelfSessionKey: string = '';
  private observedLivePlanSessions: Set<string> = new Set<string>();
  @Local caretOffset: number = 0;
  @Local debouncedMentionCandidates: MentionCandidateDto[] = [];
  @Local private mentionSearching: boolean = false;
  @Local private mentionHasSettledEmpty: boolean = false;
  @Local showSendBehaviorMenu: boolean = false;
  @Local showAttachmentPopover: boolean = false;
  @Local draggingQueuePrompt: boolean = false;
  @Local private expandedQueuedPromptId: string = '';
  @Local private interruptPending: boolean = false;
  @Local private lastMeasuredCardHeightVp: number = 96;
  @Local private rightActionSymbolTrigger: number = 0;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private composerStore: OrbitComposerStore = OrbitHarmonyStore.getInstance().composerStore;
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  @Local private stageStore: OrbitStageStore = OrbitHarmonyStore.getInstance().stageStore;
  private mentionDebounceTimerId: number = -1;
  private mentionDebounceSeq: number = 0;
  private lastMentionQueryKey: string = '';
  private mentionCandidatesQueryKey: string = '';
  private lastRightActionSymbolKey: string = '';
  private lastSubmitAtMs: number = 0;
  private interruptPendingTimerId: number = -1;
  private deferredPopupTimerId: number = -1;
  private caretSyncTimerId: number = -1;
  private lastReportedAutocompleteHeightVp: number = 0;
  private lastSyncedTextSnapshot: string = '';
  private pressedCtrl: boolean = false;
  private pressedMeta: boolean = false;
  private caretState: ComposerCaretState = createInitialComposerCaretState();
  // @SuppressWarnings syscap
  private readonly textAreaController: TextAreaController = new TextAreaController();
  private readonly attachmentHScroller: Scroller = new Scroller();

  aboutToAppear(): void {
    this.lastRightActionSymbolKey = this.rightActionSymbolKey(this.rightAction);
    const initialText = this.store.composerText;
    this.lastSyncedTextSnapshot = initialText;
    const len = initialText.length;
    this.caretOffset = len;
    this.caretState = {
      caretOffset: len,
      selectionStart: len,
      selectionEnd: len,
      prevSelectionStart: len,
      prevSelectionEnd: len,
      hasUnconsumedSelection: false
    };
    this.syncComposerOverlayToStore();
    this.syncPlanShelfLifecycle(true);
  }

  aboutToDisappear(): void {
    this.clearMentionDebounceTimer();
    this.clearDeferredPopupTimer();
    this.clearCaretSyncTimer();
    this.clearInterruptPending();
    this.draggingQueuePrompt = false;
    this.isTextAreaFocused = false;
    this.pressedCtrl = false;
    this.pressedMeta = false;
    if (this.lastReportedAutocompleteHeightVp !== 0) {
      this.lastReportedAutocompleteHeightVp = 0;
      this.onAutocompleteHeightChange(0);
    }
    this.store.setComposerOverlayState(false, null);
    this.store.flushComposerDraftNow();
  }

  private clearInterruptPendingTimer(): void {
    if (this.interruptPendingTimerId !== -1) {
      clearTimeout(this.interruptPendingTimerId);
      this.interruptPendingTimerId = -1;
    }
  }

  private clearInterruptPending(): void {
    this.clearInterruptPendingTimer();
    if (this.interruptPending) {
      this.interruptPending = false;
    }
  }

  private clearDeferredPopupTimer(): void {
    if (this.deferredPopupTimerId !== -1) {
      clearTimeout(this.deferredPopupTimerId);
      this.deferredPopupTimerId = -1;
    }
  }

  private clearCaretSyncTimer(): void {
    if (this.caretSyncTimerId !== -1) {
      clearTimeout(this.caretSyncTimerId);
      this.caretSyncTimerId = -1;
    }
  }

  private scheduleCaretPosition(pos: number): void {
    this.clearCaretSyncTimer();
    const targetPos = Math.max(0, pos);
    this.caretSyncTimerId = setTimeout((): void => {
      this.caretSyncTimerId = -1;
      try {
        const clamped = Math.max(0, Math.min(targetPos, this.store.composerText.length));
        this.textAreaController.caretPosition(clamped);
      } catch (_err) {
        // TextArea may be detached or unfocused before the deferred tick fires.
      }
    }, 0);
  }

  private runAfterKeyboardDismiss(action: () => void): void {
    this.clearDeferredPopupTimer();
    const keyboardOpen =
      this.effectiveKeyboardHeightVp > 0 || this.store.keyboardHeightVp > 0;
    dismissHarmonyKeyboard(this.getUIContext());
    if (!keyboardOpen) {
      action();
      return;
    }
    this.deferredPopupTimerId = setTimeout((): void => {
      this.deferredPopupTimerId = -1;
      action();
    }, DEFERRED_POPUP_AFTER_KEYBOARD_MS);
  }

  private permissionMenuOptions(): MenuOptions {
    const opts = orbitNativeMenuOptions(Placement.TopRight);
    opts.aboutToAppear = (): void => {
      dismissHarmonyKeyboard(this.getUIContext());
    };
    return opts;
  }

  private isAutocompletePopupShowing(): boolean {
    const trig = this.activeTrigger;
    if (trig === null) {
      return false;
    }
    if (trig.kind === 'slash') {
      return this.slashCandidates.length > 0;
    }
    return (
      trig.kind === 'mention' &&
      (this.debouncedMentionCandidates.length > 0 ||
        this.mentionSearching ||
        this.mentionHasSettledEmpty)
    );
  }

  private dismissComposerOverlays(): boolean {
    if (this.showAttachmentPopover) {
      this.showAttachmentPopover = false;
      return true;
    }
    if (this.showSendBehaviorMenu) {
      this.showSendBehaviorMenu = false;
      return true;
    }
    const trig = this.activeTrigger;
    if (trig !== null && this.isAutocompletePopupShowing()) {
      this.clearMentionDebounceTimer();
      this.mentionDebounceSeq += 1;
      this.mentionCandidatesQueryKey = '';
      this.mentionSearching = false;
      this.mentionHasSettledEmpty = false;
      this.dismissedTriggerToken = trig.rawToken;
      this.debouncedMentionCandidates = [];
      return true;
    }
    if (this.planShelfExpanded) {
      this.planShelfExpanded = false;
      this.syncComposerOverlayToStore();
      return true;
    }
    if (this.goalShelfExpanded) {
      this.goalShelfExpanded = false;
      this.goalShelfCollapseSeq += 1;
      this.syncComposerOverlayToStore();
      return true;
    }
    return false;
  }

  private syncComposerOverlayToStore(): void {
    const visible =
      this.showAttachmentPopover ||
      (this.showSendBehaviorMenu && this.rightAction === 'send_busy') ||
      this.isAutocompletePopupShowing() ||
      this.planShelfExpanded ||
      this.goalShelfExpanded;
    this.store.setComposerOverlayState(
      visible,
      visible ? (): boolean => this.dismissComposerOverlays() : null
    );
  }

  @Monitor('isActiveTurnBusy')
  onActiveTurnBusyChanged(_mon: IMonitor): void {
    if (!this.isActiveTurnBusy) {
      this.clearInterruptPending();
    }
    this.syncPlanShelfLifecycle(false);
  }

  @Monitor('stageStore.activeAuxRevision', 'stageStore.activeSession')
  onStagePlanStepsChanged(_mon: IMonitor): void {
    this.syncPlanShelfLifecycle(false);
  }

  @Monitor('rightAction', 'store.activeTurnSendBehavior')
  onRightActionChanged(_mon: IMonitor): void {
    const nextAction = this.rightAction;
    const nextSymbolKey = this.rightActionSymbolKey(nextAction);
    if (this.lastRightActionSymbolKey.length > 0 && this.lastRightActionSymbolKey !== nextSymbolKey) {
      this.rightActionSymbolTrigger += 1;
    }
    this.lastRightActionSymbolKey = nextSymbolKey;
    if (nextAction !== 'send_busy' && this.showSendBehaviorMenu) {
      this.showSendBehaviorMenu = false;
    }
    if (!this.isAgentBusy()) {
      this.clearInterruptPending();
    }
    this.syncComposerOverlayToStore();
  }

  @Monitor('store.workspaceFiles')
  onWorkspaceFilesChanged(_mon: IMonitor): void {
    const trig = this.activeTrigger;
    if (trig !== null && trig.kind === 'mention') {
      this.scheduleMentionRanking(true);
    }
  }

  @Monitor('composerStore.text')
  onComposerTextChangedExternally(_mon: IMonitor): void {
    const nextText = this.composerStore.text;
    if (nextText === this.lastSyncedTextSnapshot) {
      return;
    }
    this.lastSyncedTextSnapshot = nextText;
    const len = nextText.length;
    if (len === 0) {
      if (this.caretOffset !== 0) {
        this.caretOffset = 0;
      }
      this.caretState = createInitialComposerCaretState();
      this.scheduleMentionRanking();
      return;
    }
    if (this.caretOffset > len || (this.caretOffset === 0 && !this.store.shellStore.isTextInputFocused)) {
      this.caretOffset = len;
      this.caretState = {
        caretOffset: len,
        selectionStart: len,
        selectionEnd: len,
        prevSelectionStart: len,
        prevSelectionEnd: len,
        hasUnconsumedSelection: false
      };
    }
    this.scheduleMentionRanking();
  }

  @Monitor(
    'showAttachmentPopover',
    'showSendBehaviorMenu',
    'dismissedTriggerToken',
    'caretOffset',
    'debouncedMentionCandidates',
    'mentionSearching',
    'mentionHasSettledEmpty',
    'composerStore.text',
    'composerStore.slashDirective',
    'store.slashCommands',
    'store.composerFastMode',
    'store.composerModel',
    'store.composerProvider'
  )
  onComposerOverlayStateChanged(_mon: IMonitor): void {
    this.syncComposerOverlayToStore();
  }

  @Monitor('fleetStore.selectedHostId', 'store.selectedAgentId', 'store.activeCwd')
  onComposerScopeChanged(_mon: IMonitor): void {
    this.clearMentionDebounceTimer();
    this.clearDeferredPopupTimer();
    this.clearCaretSyncTimer();
    this.clearInterruptPending();
    this.pressedCtrl = false;
    this.pressedMeta = false;
    this.planShelfExpanded = false;
    this.expandedQueuedPromptId = '';
    this.mentionDebounceSeq += 1;
    this.lastMentionQueryKey = '';
    this.mentionCandidatesQueryKey = '';
    this.mentionSearching = false;
    this.mentionHasSettledEmpty = false;
    this.debouncedMentionCandidates = [];
    this.showAttachmentPopover = false;
    this.showSendBehaviorMenu = false;
    this.draggingQueuePrompt = false;
    try {
      this.attachmentHScroller.scrollEdge(Edge.Start);
    } catch (_err) {
      // Attachment strip scroller may not be attached when no chips are shown.
    }
    const scopeText = this.store.composerText;
    this.lastSyncedTextSnapshot = scopeText;
    const len = scopeText.length;
    this.caretOffset = len;
    this.caretState = {
      caretOffset: len,
      selectionStart: len,
      selectionEnd: len,
      prevSelectionStart: len,
      prevSelectionEnd: len,
      hasUnconsumedSelection: false
    };
    this.syncComposerOverlayToStore();
    this.syncPlanShelfLifecycle(true);
  }

  private clearMentionDebounceTimer(): void {
    if (this.mentionDebounceTimerId !== -1) {
      clearTimeout(this.mentionDebounceTimerId);
      this.mentionDebounceTimerId = -1;
    }
  }

  @Computed
  get activeTrigger(): CaretTriggerMatch | null {
    const text = this.store.composerText;
    if (text.length === 0) {
      return null;
    }
    const safePos = Math.max(0, Math.min(this.caretOffset, text.length));
    const match = detectActiveTriggerAtCaret(text, safePos);
    if (match === null) {
      return null;
    }
    if (match.kind === 'slash' && this.store.activeSlashDirective.length > 0) {
      return null;
    }
    if (this.dismissedTriggerToken === match.rawToken) {
      return null;
    }
    return match;
  }

  @Computed
  get modelTriggerSnapshot(): ComposerModelTriggerSnapshot {
    const hostId = this.fleetStore.selectedHostId;
    const rev = this.fleetStore.hostDetailRevision;
    const detail = this.fleetStore.currentHostDetail;
    const provider = this.store.composerProvider;
    const model = this.store.composerModel;
    const effort = this.store.composerEffort;
    if (rev < 0 && hostId.length < 0 && detail === null) {
      return {
        modelLabel: 'Default',
        effortSlug: '',
        effortLabel: '',
        effortShortLabel: '',
        hasEffort: false,
        pillLabel: 'Default',
        supportsFastMode: false
      };
    }
    const resolved = this.store.resolveModelSelectionFromCore(provider, model, effort);
    let modelLabel = resolved !== null
      ? resolved.selected_model_label
      : model.trim();
    if (modelLabel.length === 0) {
      const specs = this.store.modelsForProvider(provider);
      modelLabel = specs.length > 0 ? specs[0].label : 'Default';
    }
    if (provider === 'claude_code' && modelLabel.startsWith('Claude ')) {
      modelLabel = modelLabel.substring('Claude '.length).trim();
    }
    const effortSlug = resolved !== null ? (resolved.selected_effort ?? '') : effort.trim();
    const effortLabel = resolved !== null ? (resolved.selected_effort_label ?? '') : '';
    const hasEffort = effortSlug.length > 0 || effortLabel.length > 0;
    const effortShortLabel: ResourceStr = hasEffort
      ? localizedShortEffortResource(
          effortSlug.length > 0 ? effortSlug : effortLabel,
          effortLabel
        )
      : '';
    const pillLabel = effortLabel.length > 0 ? `${modelLabel} ${effortLabel}` : modelLabel;
    const supportsFastMode = this.store.providerModelSupportsFastMode(provider, model);
    return {
      modelLabel: modelLabel,
      effortSlug: effortSlug,
      effortLabel: effortLabel,
      effortShortLabel: effortShortLabel,
      hasEffort: hasEffort,
      pillLabel: pillLabel,
      supportsFastMode: supportsFastMode
    };
  }

  @Computed
  get slashCandidates(): SlashCommandDto[] {
    const trig = this.activeTrigger;
    if (trig === null || trig.kind !== 'slash') {
      return [];
    }
    return this.store.filterSlashCommands(trig.query);
  }

  @Computed
  get shouldHideProgressShelves(): boolean {
    return (
      this.isAutocompletePopupShowing() ||
      (this.store.keyboardHeightVp > 0 && this.isTextAreaFocused)
    );
  }

  @Computed
  get slashCandidateRows(): SlashCandidateRowModel[] {
    const cmds = this.slashCandidates;
    const out: SlashCandidateRowModel[] = [];
    for (let i = 0; i < cmds.length; i++) {
      const cmd = cmds[i];
      out.push({
        cmd: cmd,
        cleanDescription: resolveLocalizedSlashCommandDesc(cmd.id, cmd.description)
      });
    }
    return out;
  }

  private buildMentionQueryKey(scopeHost: string, scopeCwd: string, query: string): string {
    return `${scopeHost}::${scopeCwd}::${this.store.workspaceFiles.length}::${query}`;
  }

  private resolveAutocompleteListMaxHeightVp(): number {
    const winH = this.store.windowHeightVp;
    if (!Number.isFinite(winH) || winH <= 0) {
      return 232;
    }
    const kbH = Math.max(0, this.effectiveKeyboardHeightVp);
    const avail = winH - kbH - 104 - this.lastMeasuredCardHeightVp - 80;
    return Math.max(96, Math.min(232, Math.floor(avail)));
  }

  private scheduleMentionRanking(force: boolean = false): void {
    const trig = this.activeTrigger;
    if (trig === null || trig.kind !== 'mention') {
      this.clearMentionDebounceTimer();
      this.mentionDebounceSeq += 1;
      this.lastMentionQueryKey = '';
      this.mentionCandidatesQueryKey = '';
      this.mentionSearching = false;
      this.mentionHasSettledEmpty = false;
      if (this.debouncedMentionCandidates.length > 0) {
        this.debouncedMentionCandidates = [];
      }
      return;
    }
    const scopeHost = this.store.selectedHostId;
    const scopeCwd = this.store.activeCwd;
    const queryKey = this.buildMentionQueryKey(scopeHost, scopeCwd, trig.query);
    if (
      !force &&
      queryKey === this.mentionCandidatesQueryKey &&
      (this.debouncedMentionCandidates.length > 0 || this.mentionHasSettledEmpty)
    ) {
      this.mentionSearching = false;
      return;
    }
    // Keep existing candidates mounted (dimmed & click-disabled via `mentionSearching`) during
    // the 80 ms debounce window so the popover never flashes/collapses between keystrokes (P1-32).
    if (force || this.mentionCandidatesQueryKey !== queryKey) {
      this.mentionCandidatesQueryKey = '';
    }
    this.mentionSearching = true;
    this.mentionHasSettledEmpty = false;
    this.store.ensureWorkspaceFilesLoaded();
    this.clearMentionDebounceTimer();
    this.mentionDebounceSeq += 1;
    const expectedSeq = this.mentionDebounceSeq;
    const capturedQuery = trig.query;
    this.mentionDebounceTimerId = setTimeout((): void => {
      this.mentionDebounceTimerId = -1;
      if (
        expectedSeq !== this.mentionDebounceSeq ||
        this.store.selectedHostId !== scopeHost ||
        this.store.activeCwd !== scopeCwd
      ) {
        return;
      }
      const latestTrig = this.activeTrigger;
      if (latestTrig === null || latestTrig.kind !== 'mention' || latestTrig.query !== capturedQuery) {
        this.mentionCandidatesQueryKey = '';
        this.mentionSearching = false;
        this.mentionHasSettledEmpty = false;
        this.debouncedMentionCandidates = [];
        return;
      }
      const settledKey = this.buildMentionQueryKey(scopeHost, scopeCwd, capturedQuery);
      const ranked = this.store.rankMentionCandidates(capturedQuery, 40);
      this.lastMentionQueryKey = settledKey;
      this.mentionCandidatesQueryKey = settledKey;
      this.debouncedMentionCandidates = ranked;
      this.mentionSearching = false;
      this.mentionHasSettledEmpty = ranked.length === 0;
    }, MENTION_RANK_DEBOUNCE_MS);
  }

  private permissionModeSymbol(mode: string): Resource {
    const slug = normalizeModeSlug(mode);
    if (slug === 'auto') {
      return $r('sys.symbol.checkmark_shield');
    }
    if (slug === 'accept_edits') {
      return $r('sys.symbol.doc_plaintext_and_pencil');
    }
    if (slug === 'full_access') {
      return $r('sys.symbol.key_shield_slash');
    }
    return $r('sys.symbol.security_shield');
  }

  @Builder
  private buildModelPickerSheet() {
    ModelPickerSheet()
  }

  private isAgentBusy(): boolean {
    return this.store.isActiveAgentRunning() || this.store.isActiveAgentAwaitingPermission();
  }

  @Computed
  get isActiveTurnBusy(): boolean {
    return this.isAgentBusy();
  }

  @Computed
  get hasActiveApprovalGate(): boolean {
    return (
      this.store.stagePendingPlanApproval !== null ||
      this.store.pendingPermissions.length > 0 ||
      this.store.pendingQuestions.length > 0
    );
  }

  @Computed
  get isHostDisconnectedOrOffline(): boolean {
    if (this.store.isNetworkOffline) {
      return true;
    }
    const hostId = this.fleetStore.selectedHostId;
    if (hostId.length === 0) {
      return false;
    }
    const rev = this.fleetStore.hostDetailRevision;
    if (rev < 0) {
      return false;
    }
    const host = resolveSelectedHost(this.store);
    if (host !== null && host.host_id === hostId) {
      return !isHostConnectionOnline(host.connection_state);
    }
    const hosts = this.store.hosts;
    for (let i = 0; i < hosts.length; i++) {
      if (hosts[i].host_id === hostId) {
        return !isHostConnectionOnline(hosts[i].connection_state);
      }
    }
    return false;
  }

  private isBarePlanDirective(): boolean {
    return (
      this.store.activeSlashDirective.trim().toLowerCase() === '/plan' &&
      this.store.composerText.trim().length === 0 &&
      this.store.stagedAttachments.length === 0 &&
      this.store.composerBadges.length === 0 &&
      this.store.quotedSnippets.length === 0
    );
  }

  private canSend(): boolean {
    if (this.isBarePlanDirective()) {
      return false;
    }
    return this.store.hasComposerDraftContent();
  }

  private isEffectiveBusySteer(): boolean {
    return (
      !this.store.isActiveAgentAwaitingPermission() &&
      this.store.activeTurnSendBehavior === 'steer'
    );
  }

  @Computed
  get rightAction(): ComposerRightActionKind {
    return resolveHarmonyComposerRightAction(
      this.store.isVoiceRecording,
      this.isAgentBusy(),
      this.canSend()
    );
  }

  private rightActionSymbolKey(action: ComposerRightActionKind): string {
    if (action === 'voice_stop' || action === 'stop') {
      return 'square';
    }
    if (action === 'send_busy') {
      return this.isEffectiveBusySteer() ? 'arrow_up_steer' : 'arrow_up_queue';
    }
    if (action === 'send_idle') {
      return 'arrow_up';
    }
    return 'mic';
  }

  private rightActionSymbol(): Resource {
    const action = this.rightAction;
    if (action === 'voice_stop' || action === 'stop') {
      return $r('sys.symbol.square_fill');
    }
    if (action === 'send_busy') {
      return this.isEffectiveBusySteer()
        ? $r('sys.symbol.arrow_up_circle')
        : $r('sys.symbol.arrow_up_to_line');
    }
    if (action === 'send_idle') {
      return $r('sys.symbol.arrow_up');
    }
    return $r('sys.symbol.mic');
  }

  private rightActionIconSize(): number {
    const action = this.rightAction;
    if (action === 'voice_stop' || action === 'stop') {
      return 11;
    }
    if (action === 'send_busy' && this.isEffectiveBusySteer()) {
      return 16;
    }
    return 15;
  }

  private rightActionIconColor(): ResourceColor {
    const action = this.rightAction;
    if (action === 'stop') {
      return ORBIT_COLOR.statusDanger;
    }
    if (action === 'voice_idle') {
      return ORBIT_COLOR.iconPrimary;
    }
    return ORBIT_COLOR.onAccent;
  }

  private rightActionBgColor(): ResourceColor {
    const action = this.rightAction;
    if (action === 'stop' || action === 'voice_idle') {
      return ORBIT_COLOR.subtleSurface;
    }
    return ORBIT_COLOR.accentPrimaryFill;
  }

  private rightActionOpacity(): number {
    const action = this.rightAction;
    if (action === 'stop' && this.interruptPending) {
      return 0.55;
    }
    if (action === 'send_idle' || action === 'send_busy') {
      if (this.store.isStagingAttachment) {
        return 0.62;
      }
      if (this.isHostDisconnectedOrOffline) {
        return 0.68;
      }
    }
    return 1;
  }

  private rightActionA11yLabel(): Resource {
    const action = this.rightAction;
    if (action === 'voice_stop') {
      return $r('app.string.composer_voice_stop');
    }
    if (action === 'stop') {
      return $r('app.string.a11y_stop_agent');
    }
    if (action === 'voice_idle') {
      return $r('app.string.composer_voice_start');
    }
    if (action === 'send_busy') {
      return this.isEffectiveBusySteer()
        ? $r('app.string.a11y_steer_prompt')
        : $r('app.string.a11y_queue_prompt');
    }
    return $r('app.string.action_send');
  }

  private requestInterruptAgent(): void {
    if (this.interruptPending) {
      return;
    }
    this.interruptPending = true;
    this.clearInterruptPendingTimer();
    this.interruptPendingTimerId = setTimeout((): void => {
      this.interruptPendingTimerId = -1;
      this.interruptPending = false;
    }, INTERRUPT_PENDING_TIMEOUT_MS);
    this.store.interruptCurrentAgent();
  }

  private handleRightActionClick(): void {
    const action = this.rightAction;
    if (
      (action === 'stop' || action === 'voice_idle') &&
      Date.now() - this.lastSubmitAtMs < POST_SUBMIT_DOUBLE_TAP_COOLDOWN_MS
    ) {
      return;
    }
    if (action === 'voice_stop') {
      const prevLen = this.store.composerText.length;
      this.store.finishVoiceDictation();
      if (this.store.composerText.length === prevLen) {
        this.store.triggerHapticPreset('selection');
      }
      return;
    }
    if (action === 'send_busy') {
      if (this.showSendBehaviorMenu) {
        return;
      }
      this.dispatchWithBehavior(this.store.activeTurnSendBehavior);
      return;
    }
    if (action === 'stop') {
      this.requestInterruptAgent();
      return;
    }
    if (action === 'send_idle') {
      this.dispatchWithBehavior(this.store.activeTurnSendBehavior);
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.startVoiceDictation(this.getUIContext().getHostContext());
  }

  private dispatchWithBehavior(behavior: ActiveTurnSendBehavior): void {
    this.showSendBehaviorMenu = false;
    if (this.store.isStagingAttachment) {
      this.store.showToastResource($r('app.string.composer_staging_wait_toast'), false);
      return;
    }
    if (!this.canSend()) {
      return;
    }
    this.lastSubmitAtMs = Date.now();
    this.store.submitComposerWithBehavior(
      behavior,
      undefined,
      this.store.composerHasVoiceOrigin
    );
  }

  private handleComposerKeyboardSubmit(event?: SubmitEvent): void {
    if (Date.now() - this.lastSubmitAtMs < 180) {
      return;
    }
    if (this.store.isStagingAttachment) {
      this.dispatchWithBehavior(this.store.activeTurnSendBehavior);
      if (event !== undefined) {
        event.keepEditableState();
      }
      return;
    }
    if (!this.canSend()) {
      if (event !== undefined) {
        event.keepEditableState();
      }
      return;
    }
    this.dispatchWithBehavior(this.store.activeTurnSendBehavior);
  }

  private queryCtrlPressed(event: KeyEvent): boolean {
    if (event.getModifierKeyState !== undefined) {
      try {
        return event.getModifierKeyState(['Ctrl']);
      } catch (_err) {
        return this.pressedCtrl;
      }
    }
    return this.pressedCtrl;
  }

  private handleTextAreaKeyEvent(event: KeyEvent): void {
    const kc = event.keyCode;
    const isDown = event.type === KeyType.Down;
    if (kc === KeyCode.KEYCODE_CTRL_LEFT || kc === KeyCode.KEYCODE_CTRL_RIGHT) {
      this.pressedCtrl = isDown;
      return;
    }
    if (kc === KeyCode.KEYCODE_META_LEFT || kc === KeyCode.KEYCODE_META_RIGHT) {
      this.pressedMeta = isDown;
      return;
    }
    if (!isDown) {
      return;
    }
    if (kc === KeyCode.KEYCODE_ENTER || kc === KeyCode.KEYCODE_NUMPAD_ENTER) {
      const hasCtrl = this.queryCtrlPressed(event);
      if (!hasCtrl) {
        this.pressedCtrl = false;
      }
      if (event.metaKey === 0) {
        this.pressedMeta = false;
      }
      const hasMeta = event.metaKey === 1 || (event.metaKey !== 0 && this.pressedMeta);
      if (hasCtrl || hasMeta) {
        event.stopPropagation();
        if (this.store.isStagingAttachment || this.canSend()) {
          this.dispatchWithBehavior(this.store.activeTurnSendBehavior);
        }
        return;
      }
    }
    if (
      kc === KeyCode.KEYCODE_DEL &&
      this.store.composerText.length === 0 &&
      this.store.activeSlashDirective.length > 0
    ) {
      this.store.clearSlashDirective();
    }
  }

  private resolveQueuedBadgeIcon(kind: string): OrbitSymbolSource | null {
    if (kind === 'skill') {
      return $r('sys.symbol.wand_and_stars');
    }
    if (kind === 'command') {
      return OrbitGlyph.TERMINAL;
    }
    if (kind === 'folder') {
      return $r('sys.symbol.folder');
    }
    if (kind === 'pr') {
      return OrbitGlyph.GIT_PULL_REQUEST;
    }
    if (kind === 'web') {
      return $r('sys.symbol.website');
    }
    return null;
  }

  private resolveQueuedImageLocalUri(
    qItem: QueuedPromptItem,
    badge: PromptBadgeDto,
    imageIndex: number
  ): string {
    const attachments = qItem.stagedAttachments;
    const badgePath = badge.path !== undefined && badge.path !== null ? badge.path.trim() : '';
    let seenImageIdx = 0;
    let positionalFallback = '';
    for (let i = 0; i < attachments.length; i++) {
      const att = attachments[i];
      if (!att.isImage || att.localUri.length === 0) {
        continue;
      }
      if (
        (badgePath.length > 0 && att.path === badgePath) ||
        (badge.label.length > 0 && att.filename === badge.label)
      ) {
        return att.localUri;
      }
      if (seenImageIdx === imageIndex && positionalFallback.length === 0) {
        positionalFallback = att.localUri;
      }
      seenImageIdx += 1;
    }
    return positionalFallback;
  }

  @Computed
  get queuedPromptRows(): QueuedPromptRowModel[] {
    const items = this.store.activeQueuedPrompts;
    const rows: QueuedPromptRowModel[] = [];
    for (let i = 0; i < items.length; i++) {
      const qItem = items[i];
      const imageBadges: PromptBadgeDto[] = [];
      const otherBadges: QueuedOtherBadgeModel[] = [];
      let totalOther = 0;
      for (let bIdx = 0; bIdx < qItem.badges.length; bIdx++) {
        const b = qItem.badges[bIdx];
        if (b.kind === 'image') {
          imageBadges.push(b);
        } else {
          totalOther += 1;
          if (otherBadges.length < MAX_QUEUED_OTHER_BADGES) {
            otherBadges.push({
              key: `${qItem.id}_badge_${bIdx}_${b.kind}_${b.label}`,
              kind: b.kind,
              label: b.label,
              icon: b.kind === 'slash'
                ? slashCommandSymbol(b.label.startsWith('/') ? b.label.substring(1) : b.label)
                : this.resolveQueuedBadgeIcon(b.kind)
            });
          }
        }
      }
      const visibleCount = Math.min(imageBadges.length, MAX_QUEUED_IMAGE_THUMBS);
      const extraCount = Math.max(0, imageBadges.length - MAX_QUEUED_IMAGE_THUMBS);
      const imageThumbs: QueuedImageThumbModel[] = [];
      let thumbUriCount = 0;
      for (let tIdx = 0; tIdx < visibleCount; tIdx++) {
        const b = imageBadges[tIdx];
        const badgePath = b.path !== undefined && b.path !== null ? b.path : '';
        const localUri = this.resolveQueuedImageLocalUri(qItem, b, tIdx);
        if (localUri.length > 0) {
          thumbUriCount += 1;
        }
        imageThumbs.push({
          key: `${qItem.id}_img_${tIdx}_${badgePath}_${b.label}`,
          label: b.label,
          localUri: localUri,
          overflowCount: tIdx === visibleCount - 1 ? extraCount : 0
        });
      }
      const trimmedPrompt = qItem.displayPrompt.trim();
      rows.push({
        item: qItem,
        key: `${qItem.id}_${imageBadges.length}_${thumbUriCount}_${totalOther}_${trimmedPrompt}`,
        trimmedPrompt: trimmedPrompt,
        imageTotalCount: imageBadges.length,
        imageThumbs: imageThumbs,
        otherBadges: otherBadges,
        hiddenOtherCount: Math.max(0, totalOther - MAX_QUEUED_OTHER_BADGES)
      });
    }
    return rows;
  }

  private isAttachmentScopeUnchanged(
    originHost: string,
    originAgent: string,
    originCwd: string,
    originGen: number
  ): boolean {
    return (
      this.store.selectedHostId === originHost &&
      this.store.selectedAgentId === originAgent &&
      this.store.activeCwd === originCwd &&
      this.store.getComposerAttachmentGeneration() === originGen
    );
  }

  private isPickerUserCancellation(err: Object): boolean {
    const raw = err instanceof Error ? err.message : String(err);
    const lower = raw.toLowerCase();
    return lower.includes('cancel') || lower.includes('abort');
  }

  private async pickPhotos(): Promise<void> {
    const originHost = this.store.selectedHostId;
    const originAgent = this.store.selectedAgentId;
    const originCwd = this.store.activeCwd;
    const originGen = this.store.getComposerAttachmentGeneration();
    const frozenScope: FrozenAttachmentScope = {
      hostId: originHost,
      agentId: originAgent,
      cwd: originCwd,
      attachmentGen: originGen
    };
    try {
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = 4;
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const result = await photoPicker.select(opts);
      const uris: string[] = result.photoUris;
      for (let i = 0; i < uris.length; i++) {
        if (!this.isAttachmentScopeUnchanged(originHost, originAgent, originCwd, originGen)) {
          return;
        }
        await this.store.attachPhotoUri(uris[i], frozenScope);
      }
    } catch (e) {
      const errObj = e as Object;
      orbitLogWarn('OrbitComposer', 'PhotoViewPicker error', errObj);
      if (!this.isPickerUserCancellation(errObj)) {
        this.store.showToastResource($r('app.string.composer_picker_failed_toast'), true);
      }
    }
  }

  private async launchCamera(): Promise<void> {
    const originHost = this.store.selectedHostId;
    const originAgent = this.store.selectedAgentId;
    const originCwd = this.store.activeCwd;
    const originGen = this.store.getComposerAttachmentGeneration();
    const frozenScope: FrozenAttachmentScope = {
      hostId: originHost,
      agentId: originAgent,
      cwd: originCwd,
      attachmentGen: originGen
    };
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.Context;
      const profile: cameraPicker.PickerProfile = {
        cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK
      };
      const result = await cameraPicker.pick(hostCtx, [cameraPicker.PickerMediaType.PHOTO], profile);
      if (!this.isAttachmentScopeUnchanged(originHost, originAgent, originCwd, originGen)) {
        return;
      }
      if (result.resultCode === 0 && result.resultUri.length > 0) {
        await this.store.attachPhotoUri(result.resultUri, frozenScope);
      }
    } catch (e) {
      const errObj = e as Object;
      orbitLogWarn('OrbitComposer', 'cameraPicker error', errObj);
      if (!this.isPickerUserCancellation(errObj)) {
        this.store.showToastResource($r('app.string.composer_picker_failed_toast'), true);
      }
    }
  }

  private async pickFiles(): Promise<void> {
    const originHost = this.store.selectedHostId;
    const originAgent = this.store.selectedAgentId;
    const originCwd = this.store.activeCwd;
    const originGen = this.store.getComposerAttachmentGeneration();
    const frozenScope: FrozenAttachmentScope = {
      hostId: originHost,
      agentId: originAgent,
      cwd: originCwd,
      attachmentGen: originGen
    };
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.Context;
      const docOpts = new picker.DocumentSelectOptions();
      docOpts.maxSelectNumber = 4;
      const docPicker = new picker.DocumentViewPicker(hostCtx);
      const uris: string[] = await docPicker.select(docOpts);
      for (let i = 0; i < uris.length; i++) {
        if (!this.isAttachmentScopeUnchanged(originHost, originAgent, originCwd, originGen)) {
          return;
        }
        await this.store.attachDocumentUri(uris[i], frozenScope);
      }
    } catch (e) {
      const errObj = e as Object;
      orbitLogWarn('OrbitComposer', 'DocumentViewPicker error', errObj);
      if (!this.isPickerUserCancellation(errObj)) {
        this.store.showToastResource($r('app.string.composer_picker_failed_toast'), true);
      }
    }
  }

  private pasteAuthorizedClipboardImage(): void {
    this.showAttachmentPopover = false;
    void this.store.pasteAuthorizedClipboardImageForActiveScope();
  }

  private candidateSymbol(candidate: MentionCandidateDto): OrbitSymbolSource {
    if (candidate.kind === 'staged') {
      return OrbitGlyph.GIT_COMPARE;
    }
    if (candidate.kind === 'git_diff') {
      return OrbitGlyph.FILE_DIFF;
    }
    if (candidate.kind === 'terminal') {
      return OrbitGlyph.TERMINAL_SQUARE;
    }
    if (candidate.kind === 'folder' || candidate.kind === 'folder_hint') {
      return $r('sys.symbol.folder');
    }
    if (candidate.kind === 'web' || candidate.kind === 'web_hint') {
      return $r('sys.symbol.website');
    }
    if (candidate.kind === 'pr') {
      return OrbitGlyph.GIT_PULL_REQUEST;
    }
    if (candidate.kind === 'path_rule') {
      return $r('sys.symbol.doc_text');
    }
    if (candidate.kind === 'workspace_peer') {
      return $r('sys.symbol.person_2');
    }
    return resolveSemanticFileSymbol(candidate.title);
  }

  private selectSlashCommand(cmd: SlashCommandDto, trig: CaretTriggerMatch): void {
    const text = this.store.composerText;
    const before = text.substring(0, trig.startIndex);
    const after = text.substring(trig.endIndex).trimStart();
    const rawJoined = `${before}${after}`;
    const cleaned = rawJoined.trimStart();
    const leadingTrimmed = rawJoined.length - cleaned.length;
    const nextCaret = Math.max(0, Math.min(cleaned.length, before.length - leadingTrimmed));
    this.lastSyncedTextSnapshot = cleaned;
    this.store.composerText = cleaned;
    this.caretOffset = nextCaret;
    this.caretState = {
      caretOffset: nextCaret,
      selectionStart: nextCaret,
      selectionEnd: nextCaret,
      prevSelectionStart: nextCaret,
      prevSelectionEnd: nextCaret,
      hasUnconsumedSelection: false
    };
    this.scheduleCaretPosition(nextCaret);
    this.dismissedTriggerToken = '';
    if (cmd.id === 'terminal' || cmd.id === 'settings') {
      this.store.triggerHapticPreset('selection');
    }
    this.store.executeSlashCommand(cmd);
  }

  private selectMentionCandidate(
    candidate: MentionCandidateDto,
    trig: CaretTriggerMatch
  ): void {
    const text = this.store.composerText;
    const before = text.substring(0, trig.startIndex);
    const after = text.substring(trig.endIndex);
    const token = candidate.token_label;
    const isHintToken =
      candidate.kind.endsWith('_hint') ||
      token.endsWith(':') ||
      token.endsWith('://');
    const afterStartsWithSpace = after.length > 0 && /\s/.test(after.charAt(0));
    const spacer = isHintToken || afterStartsWithSpace ? '' : ' ';
    const nextText = `${before}${token}${spacer}${after}`;
    const nextCaret = before.length + token.length + spacer.length;
    this.lastSyncedTextSnapshot = nextText;
    this.store.composerText = nextText;
    this.caretOffset = nextCaret;
    this.caretState = {
      caretOffset: nextCaret,
      selectionStart: nextCaret,
      selectionEnd: nextCaret,
      prevSelectionStart: nextCaret,
      prevSelectionEnd: nextCaret,
      hasUnconsumedSelection: false
    };
    this.scheduleCaretPosition(nextCaret);
    this.dismissedTriggerToken = '';
    this.mentionCandidatesQueryKey = '';
    this.mentionSearching = false;
    this.mentionHasSettledEmpty = false;
    if (isHintToken) {
      this.scheduleMentionRanking(true);
    } else {
      this.debouncedMentionCandidates = [];
    }
    if (candidate.kind === 'git_diff') {
      this.store.registerInlineMention(token, 'git_diff', '', false, 'Working Tree Diff');
    } else if (candidate.kind === 'staged') {
      this.store.registerInlineMention(token, 'git_diff', '', true, 'Staged Diff');
    } else if (candidate.kind === 'terminal') {
      this.store.registerInlineMention(token, 'terminal', '', false, 'Terminal');
    } else if (candidate.kind === 'file') {
      this.store.registerInlineMention(token, 'file', candidate.file_path, false, candidate.title);
    } else if (candidate.kind === 'folder') {
      this.store.registerInlineMention(token, 'folder', candidate.file_path, false, candidate.title);
    } else if (candidate.kind === 'web') {
      this.store.registerInlineMention(token, 'web', candidate.file_path, false, candidate.title);
    } else if (candidate.kind === 'pr') {
      this.store.registerInlineMention(token, 'pr', candidate.file_path, false, candidate.title);
    } else if (candidate.kind === 'path_rule') {
      this.store.registerInlineMention(token, 'path_rule', candidate.file_path, false, candidate.title);
    }
  }

  private badgeSymbol(kind: string, label: string): OrbitSymbolSource {
    if (kind === 'image') {
      return $r('sys.symbol.picture');
    }
    if (kind === 'staged') {
      return OrbitGlyph.GIT_COMPARE;
    }
    if (kind === 'diff' || kind === 'git_diff') {
      return OrbitGlyph.FILE_DIFF;
    }
    if (kind === 'terminal') {
      return OrbitGlyph.TERMINAL_SQUARE;
    }
    if (kind === 'folder') {
      return $r('sys.symbol.folder');
    }
    if (kind === 'web') {
      return $r('sys.symbol.website');
    }
    if (kind === 'pr') {
      return OrbitGlyph.GIT_PULL_REQUEST;
    }
    if (kind === 'path_rule') {
      return $r('sys.symbol.doc_text');
    }
    if (kind === 'quote') {
      return $r('sys.symbol.quote');
    }
    return resolveSemanticFileSymbol(label.startsWith('@') ? label.substring(1) : label);
  }

  @Builder
  private renderAttachmentPopover() {
    Column({ space: 0 }) {
      Button({ type: ButtonType.Normal, stateEffect: true }) {
        OrbitMenuActionRow({
          symbol: $r('sys.symbol.picture'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.composer_attach_photos'),
          iconSize: OrbitTokens.MENU_SYMBOL_SIZE,
          minRowHeight: OrbitTokens.MENU_ITEM_HEIGHT
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_HEIGHT })
      .padding(0)
      .borderRadius(14)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.showAttachmentPopover = false;
        void this.pickPhotos();
      })

      Button({ type: ButtonType.Normal, stateEffect: true }) {
        OrbitMenuActionRow({
          symbol: $r('sys.symbol.camera'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.composer_attach_camera'),
          iconSize: OrbitTokens.MENU_SYMBOL_SIZE,
          minRowHeight: OrbitTokens.MENU_ITEM_HEIGHT
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_HEIGHT })
      .padding(0)
      .borderRadius(14)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.showAttachmentPopover = false;
        void this.launchCamera();
      })

      Button({ type: ButtonType.Normal, stateEffect: true }) {
        OrbitMenuActionRow({
          symbol: $r('sys.symbol.paperclip'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.composer_attach_files'),
          iconSize: OrbitTokens.MENU_SYMBOL_SIZE,
          minRowHeight: OrbitTokens.MENU_ITEM_HEIGHT
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_HEIGHT })
      .padding(0)
      .borderRadius(14)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.showAttachmentPopover = false;
        void this.pickFiles();
      })

      Divider()
        .color(ORBIT_COLOR.hairline)
        .strokeWidth(OrbitTokens.HAIRLINE)
        .margin({
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS,
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD
        })

      PasteButton({
        icon: PasteIconStyle.LINES,
        text: PasteDescription.PASTE,
        buttonType: ButtonType.Normal
      })
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_HEIGHT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .borderRadius(14)
        .align(Alignment.Start)
        .textIconSpace(OrbitTokens.SPACE_MD)
        .fontSize(OrbitTokens.FONT_SUBHEAD)
        .fontWeight(FontWeight.Normal)
        .iconSize(OrbitTokens.MENU_SYMBOL_SIZE)
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .fontColor(ORBIT_COLOR.fgPrimary)
        .iconColor(ORBIT_COLOR.iconPrimary)
        .onClick((_event: ClickEvent, result: PasteButtonOnClickResult): void => {
          if (result === PasteButtonOnClickResult.SUCCESS) {
            this.pasteAuthorizedClipboardImage();
          } else {
            this.showAttachmentPopover = false;
            this.store.showToastResource($r('app.string.composer_paste_failed_toast'), true);
          }
        })
    }
    .width(OrbitTokens.MENU_WIDTH_SIDEBAR)
    .padding(OrbitTokens.MENU_CONTAINER_PADDING)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      symbol: params.symbol,
      symbolWeight: params.symbolWeight,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      labelInfoMaxLines: params.labelInfoMaxLines ?? 1,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? (params.symbol !== undefined ? OrbitTokens.MENU_SYMBOL_SIZE : OrbitTokens.MENU_ICON_SIZE)
    })
  }

  @Builder
  private renderMenuHeader(title: ResourceStr, isFirst: boolean = true): void {
    OrbitMenuSectionHeader({ title, isFirst })
  }

  @Builder
  private renderSendBehaviorMenu() {
    Menu() {
      MenuItemGroup() {
        this.renderMenuHeader(
          this.store.isActiveAgentAwaitingPermission()
            ? $r('app.string.composer_delivery_waiting_queue')
            : $r('app.string.composer_delivery_header'),
          true
        );
        if (!this.store.isActiveAgentAwaitingPermission()) {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.arrow_right'),
              iconColor: ORBIT_COLOR.accentPrimary,
              label: $r('app.string.settings_send_steer'),
              labelInfo: $r('app.string.composer_delivery_steer_hint'),
              selected: this.store.activeTurnSendBehavior === 'steer'
            });
          })
            .attributeModifier(orbitMenuCustomItem(false))
            .accessibilitySelected(this.store.activeTurnSendBehavior === 'steer')
            .onClick((): void => {
              this.dispatchWithBehavior('steer');
            })
        }

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.arrow_up_to_line'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.settings_send_queue'),
            labelInfo: $r('app.string.composer_delivery_queue_hint'),
            selected:
              this.store.isActiveAgentAwaitingPermission() ||
              this.store.activeTurnSendBehavior === 'queue'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .accessibilitySelected(
            this.store.isActiveAgentAwaitingPermission() ||
              this.store.activeTurnSendBehavior === 'queue'
          )
          .onClick((): void => {
            this.dispatchWithBehavior('queue');
          })
      }

      if (this.store.isActiveAgentRunning()) {
        MenuItemGroup() {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.stop_circle'),
              iconColor: ORBIT_COLOR.statusDanger,
              label: $r('app.string.composer_delivery_stop_only'),
              labelColor: ORBIT_COLOR.statusDanger,
              labelInfo: $r('app.string.composer_delivery_stop_only_hint')
            });
          })
            .attributeModifier(orbitMenuCustomItem(false))
            .enabled(!this.interruptPending)
            .onClick((): void => {
              this.showSendBehaviorMenu = false;
              this.requestInterruptAgent();
            })
        }
      }
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  private resolvedPermissionMenuWidthVp(): number {
    const winW = this.store.windowWidthVp;
    if (!Number.isFinite(winW) || winW <= 0) {
      return 304;
    }
    return Math.min(312, Math.max(OrbitTokens.MENU_WIDTH_STANDARD, winW - 32));
  }

  @Builder
  private renderPermissionModeMenu() {
    Menu() {
      MenuItemGroup() {
        this.renderMenuHeader($r('app.string.composer_perm_header'), true);
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.security_shield'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.composer_perm_always_ask'),
            labelInfo: $r('app.string.composer_perm_always_ask_hint'),
            labelInfoMaxLines: 2,
            selected: normalizeModeSlug(this.store.composerMode) === 'default'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .accessibilitySelected(normalizeModeSlug(this.store.composerMode) === 'default')
          .onClick((): void => {
            this.store.setSessionMode('default');
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.checkmark_shield'),
            iconColor: ORBIT_COLOR.accentPrimary,
            label: $r('app.string.settings_mode_auto'),
            labelInfo: $r('app.string.composer_perm_auto_hint'),
            labelInfoMaxLines: 2,
            selected: normalizeModeSlug(this.store.composerMode) === 'auto'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .accessibilitySelected(normalizeModeSlug(this.store.composerMode) === 'auto')
          .onClick((): void => {
            this.store.setSessionMode('auto');
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.doc_plaintext_and_pencil'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.settings_mode_accept_edits'),
            labelInfo: $r('app.string.composer_perm_accept_edits_hint'),
            labelInfoMaxLines: 2,
            selected: normalizeModeSlug(this.store.composerMode) === 'accept_edits'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .accessibilitySelected(normalizeModeSlug(this.store.composerMode) === 'accept_edits')
          .onClick((): void => {
            this.store.setSessionMode('accept_edits');
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.key_shield_slash'),
            iconColor: ORBIT_COLOR.statusWarning,
            label: $r('app.string.settings_mode_full_access'),
            labelInfo: $r('app.string.composer_perm_full_access_hint'),
            labelInfoMaxLines: 2,
            selected: normalizeModeSlug(this.store.composerMode) === 'full_access'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .accessibilitySelected(normalizeModeSlug(this.store.composerMode) === 'full_access')
          .onClick((): void => {
            this.store.setSessionMode('full_access');
          })
      }
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, this.resolvedPermissionMenuWidthVp()))
  }

  @Builder
  private renderAutocompletePopover() {
    if (
      this.activeTrigger !== null &&
      ((this.activeTrigger.kind === 'slash' && this.slashCandidateRows.length > 0) ||
        (this.activeTrigger.kind === 'mention' &&
          (this.debouncedMentionCandidates.length > 0 ||
            this.mentionSearching ||
            this.mentionHasSettledEmpty)))
    ) {
      Column() {
        if (this.activeTrigger.kind === 'slash') {
          List({ space: 0 }) {
            Repeat<SlashCandidateRowModel>(this.slashCandidateRows)
              .each((ri: RepeatItem<SlashCandidateRowModel>) => {
                ListItem() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      OrbitIcon({
                        icon: slashCommandSymbol(ri.item.cmd.id),
                        iconSize: 15,
                        iconColor: ORBIT_COLOR.iconSecondary
                      })
                      Text(ri.item.cmd.command)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ maxWidth: '55%' })
                        .flexShrink(1)
                      Text(ri.item.cleanDescription)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .borderRadius(14)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick((): void => {
                    const curTrig = this.activeTrigger;
                    if (curTrig !== null) {
                      this.selectSlashCommand(ri.item.cmd, curTrig);
                    }
                  })
                }
              })
              .key((row: SlashCandidateRowModel): string => `slash_${row.cmd.id}`)
              .virtualScroll({ totalCount: this.slashCandidateRows.length })
          }
          .width('100%')
          .constraintSize({ maxHeight: this.resolveAutocompleteListMaxHeightVp() })
          .cachedCount(8)
          .scrollBar(BarState.Auto)
        } else if (this.debouncedMentionCandidates.length > 0) {
          List({ space: 0 }) {
            Repeat<MentionCandidateDto>(this.debouncedMentionCandidates)
              .each((ri: RepeatItem<MentionCandidateDto>) => {
                ListItem() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      OrbitIcon({
                        icon: this.candidateSymbol(ri.item),
                        iconSize: 15,
                        iconColor: ORBIT_COLOR.iconSecondary
                      })
                      Text(ri.item.title)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ maxWidth: '55%' })
                        .flexShrink(1)
                      Text(ri.item.subtitle)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.CENTER)
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .borderRadius(14)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(this.mentionSearching ? HoverEffect.None : HoverEffect.Highlight)
                  .opacity(this.mentionSearching ? 0.5 : 1)
                  .enabled(!this.mentionSearching)
                  .onClick((): void => {
                    if (this.mentionSearching) {
                      return;
                    }
                    const curTrig = this.activeTrigger;
                    if (curTrig === null || curTrig.kind !== 'mention') {
                      return;
                    }
                    const currentQueryKey = this.buildMentionQueryKey(
                      this.store.selectedHostId,
                      this.store.activeCwd,
                      curTrig.query
                    );
                    if (this.mentionCandidatesQueryKey !== currentQueryKey) {
                      return;
                    }
                    this.selectMentionCandidate(ri.item, curTrig);
                  })
                }
              })
              .key((cand: MentionCandidateDto): string => cand.key)
              .virtualScroll({ totalCount: this.debouncedMentionCandidates.length })
          }
          .width('100%')
          .constraintSize({ maxHeight: this.resolveAutocompleteListMaxHeightVp() })
          .cachedCount(8)
          .scrollBar(BarState.Auto)
        } else if (this.mentionSearching) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitSpinner({
              spinnerSize: 13,
              tone: 'muted'
            })
            Text($r('app.string.composer_autocomplete_searching'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .alignItems(VerticalAlign.Center)
        } else {
          Row() {
            Text($r('app.string.composer_autocomplete_empty'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .padding(OrbitTokens.MENU_CONTAINER_PADDING)
      .borderRadius(OrbitTokens.HEADER_MENU_RADIUS)
      .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .shadow(ShadowStyle.OUTER_DEFAULT_MD)
      .clip(true)
      .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
      .margin({ bottom: OrbitTokens.SPACE_SM })
      .onTouch((_ev: TouchEvent): void => {})
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        const h = Math.ceil(Number(newArea.height));
        if (Number.isFinite(h) && h >= 0 && Math.abs(h - this.lastReportedAutocompleteHeightVp) >= 1) {
          this.lastReportedAutocompleteHeightVp = h;
          this.onAutocompleteHeightChange(h);
        }
      })
      .onDisAppear((): void => {
        if (this.lastReportedAutocompleteHeightVp !== 0) {
          this.lastReportedAutocompleteHeightVp = 0;
          this.onAutocompleteHeightChange(0);
        }
      })
    }
  }

  private hasAnyBusyQueuedPrompt(): boolean {
    const rows = this.queuedPromptRows;
    for (let i = 0; i < rows.length; i++) {
      if (this.store.isActiveQueueItemBusy(rows[i].item.id)) {
        return true;
      }
    }
    return false;
  }

  private confirmRemoveQueuedPrompt(itemId: string): void {
    if (this.store.isActiveQueueItemBusy(itemId)) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: $r('app.string.queue_remove_confirm_title'),
      message: $r('app.string.queue_remove_confirm_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: this.store.palette.fgSecondary,
        action: (): void => {
          // Dismissed
        }
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: this.store.palette.statusDanger,
        action: (): void => {
          if (!this.store.isActiveQueueItemBusy(itemId)) {
            if (this.expandedQueuedPromptId === itemId) {
              this.expandedQueuedPromptId = '';
            }
            void this.store.removeQueuedPrompt(itemId);
          }
        }
      }
    });
  }

  @Builder
  private renderQueuedPromptsTray() {
    if (this.queuedPromptRows.length > 0) {
      Column() {
        if (this.queuedPromptRows.length > 1) {
          Text($r('app.string.queue_count_label', this.queuedPromptRows.length))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_MICRO,
              bottom: OrbitTokens.SPACE_XS
            })
        }
        List({ space: OrbitTokens.SPACE_MICRO }) {
          ForEach(
            this.queuedPromptRows,
            (row: QueuedPromptRowModel) => {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  // Left content: drag handle / spinner / reply icon, image thumbs, inline badges, prompt text
                  Row({ space: 6 }) {
                    if (this.store.isActiveQueueItemBusy(row.item.id)) {
                      OrbitSpinner({
                        spinnerSize: 12,
                        tone: 'muted'
                      })
                    } else {
                      OrbitIcon({
                        icon: this.queuedPromptRows.length > 1
                          ? OrbitGlyph.GRIP_VERTICAL
                          : OrbitGlyph.CORNER_DOWN_RIGHT,
                        iconSize: 13,
                        iconColor: this.queuedPromptRows.length > 1
                          ? ORBIT_COLOR.fgMuted
                          : ORBIT_COLOR.fgFaint
                      })
                    }

                    if (row.imageTotalCount > 0) {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        ForEach(
                          row.imageThumbs,
                          (thumb: QueuedImageThumbModel) => {
                            Stack({ alignContent: Alignment.Center }) {
                              if (thumb.localUri.length > 0) {
                                Image(thumb.localUri)
                                  .width('100%')
                                  .height('100%')
                                  .objectFit(ImageFit.Cover)
                              } else {
                                OrbitIcon({
                                  icon: $r('sys.symbol.picture'),
                                  iconSize: 12,
                                  iconColor: ORBIT_COLOR.fgMuted
                                })
                              }
                              if (thumb.overflowCount > 0) {
                                Row() {
                                  Text(`+${thumb.overflowCount}`)
                                    .fontFamily(OrbitTokens.FAMILY_MONO)
                                    .fontFeature('"tnum" 1')
                                    .fontSize(OrbitTokens.FONT_META)
                                    .fontWeight(FontWeight.Medium)
                                    .fontColor($r('sys.color.font_on_primary'))
                                    .maxFontScale(1)
                                    .maxLines(1)
                                }
                                .width('100%')
                                .height('100%')
                                .justifyContent(FlexAlign.Center)
                                .alignItems(VerticalAlign.Center)
                                .backgroundColor(ORBIT_COLOR.overlayPillBg)
                              }
                            }
                            .width(20)
                            .height(20)
                            .borderRadius(5)
                            .backgroundColor(ORBIT_COLOR.recessed)
                            .border({
                              width: OrbitTokens.HAIRLINE,
                              color: ORBIT_COLOR.borderDefault
                            })
                            .clip(true)
                          },
                          (thumb: QueuedImageThumbModel): string => thumb.key
                        )
                      }
                      .alignItems(VerticalAlign.Center)
                      .flexShrink(0)
                    }

                    ForEach(
                      row.otherBadges,
                      (badge: QueuedOtherBadgeModel) => {
                        if (badge.kind === 'slash') {
                          Row({ space: OrbitTokens.SPACE_XS }) {
                            if (badge.icon !== null) {
                              OrbitIcon({
                                icon: badge.icon,
                                iconSize: 11,
                                iconColor: ORBIT_COLOR.accentPrimary
                              })
                            }
                            Text(badge.label)
                              .attributeModifier(
                                orbitTextMono(ORBIT_COLOR.accentPrimary, FontWeight.Medium)
                              )
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .constraintSize({ maxWidth: 96 })
                          }
                          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                          .borderRadius(OrbitTokens.RADIUS_XS)
                          .backgroundColor(ORBIT_COLOR.accentPrimarySoft)
                          .alignItems(VerticalAlign.Center)
                          .flexShrink(0)
                        } else {
                          Row({ space: OrbitTokens.SPACE_XS }) {
                            if (badge.icon !== null) {
                              OrbitIcon({
                                icon: badge.icon,
                                iconSize: 12,
                                iconColor: ORBIT_COLOR.fgMuted
                              })
                            }
                            Text(badge.label)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .constraintSize({
                                maxWidth: row.trimmedPrompt.length > 0 ? 88 : 160
                              })
                          }
                          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                          .borderRadius(OrbitTokens.RADIUS_XS)
                          .backgroundColor(ORBIT_COLOR.recessed)
                          .alignItems(VerticalAlign.Center)
                          .flexShrink(0)
                        }
                      },
                      (badge: QueuedOtherBadgeModel): string => badge.key
                    )

                    if (row.hiddenOtherCount > 0) {
                      Text(`+${row.hiddenOtherCount}`)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                        .fontFeature('"tnum" 1')
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(OrbitTokens.RADIUS_XS)
                        .backgroundColor(ORBIT_COLOR.recessed)
                        .flexShrink(0)
                    }

                    if (row.trimmedPrompt.length > 0) {
                      Text(row.trimmedPrompt)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
                        .maxLines(this.expandedQueuedPromptId === row.item.id ? 20 : 1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                    } else if (
                      row.otherBadges.length === 0 &&
                      row.imageTotalCount > 0
                    ) {
                      Text(
                        row.imageTotalCount === 1
                          ? $r('app.string.composer_imageCountOne')
                          : $r('app.string.composer_imageCountMany', row.imageTotalCount)
                      )
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                    }
                  }
                  .layoutWeight(1)
                  .clip(true)
                  .alignItems(
                    this.expandedQueuedPromptId === row.item.id
                      ? VerticalAlign.Top
                      : VerticalAlign.Center
                  )
                  .padding({
                    top: this.expandedQueuedPromptId === row.item.id ? OrbitTokens.SPACE_XS : 0,
                    bottom: this.expandedQueuedPromptId === row.item.id ? OrbitTokens.SPACE_XS : 0
                  })
                  .accessibilityStateDescription(
                    row.trimmedPrompt.length > 0
                      ? (this.expandedQueuedPromptId === row.item.id
                          ? $r('app.string.a11y_state_expanded')
                          : $r('app.string.a11y_state_collapsed'))
                      : undefined
                  )
                  .onClick((): void => {
                    if (row.trimmedPrompt.length === 0 || this.draggingQueuePrompt) {
                      return;
                    }
                    OrbitTheme.animateDisclosure(
                      this.getUIContext(),
                      this.store.shellStore.reducedMotion,
                      (): void => {
                        this.expandedQueuedPromptId =
                          this.expandedQueuedPromptId === row.item.id ? '' : row.item.id;
                      }
                    );
                    this.store.triggerHapticPreset('selection');
                  })

                  // Right controls: flat Desktop-parity text buttons (Steer/Send + Edit + Remove)
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    if (!this.store.isCurrentSessionPersonalAgent()) {
                      // Never allow Send/Steer while waiting on a pending permission or question (P0-2),
                      // or on an older v4 daemon that does not advertise `supports_safe_queue_flush` (P0-A).
                      if (this.store.isActiveAgentAwaitingPermission()) {
                        Text($r('app.string.composer_queue_waiting'))
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                      } else if (!this.store.canSafelyFlushActiveQueuedPrompt()) {
                        Text($r('app.string.stage_delivery_queued'))
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                      } else {
                        Button({ type: ButtonType.Normal, stateEffect: true }) {
                          Text(
                            this.store.isActiveAgentRunning()
                              ? $r('app.string.composer_steerAction')
                              : $r('app.string.action_send')
                          )
                            .attributeModifier(
                              orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium)
                            )
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                        }
                        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                        .responseRegion({ x: 0, y: -4, width: '100%', height: OrbitTokens.HIT_COMPACT })
                        .padding({
                          left: OrbitTokens.SPACE_SM,
                          right: OrbitTokens.SPACE_SM,
                          top: OrbitTokens.SPACE_XS,
                          bottom: OrbitTokens.SPACE_XS
                        })
                        .borderRadius(OrbitTokens.RADIUS_SM)
                        .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                        .hoverEffect(HoverEffect.Highlight)
                        .enabled(!this.store.isActiveQueueItemBusy(row.item.id))
                        .onClick((): void => {
                          if (this.store.isActiveQueueItemBusy(row.item.id)) {
                            return;
                          }
                          if (this.store.isActiveAgentRunning()) {
                            void this.store.steerQueuedPromptNow(row.item.id);
                          } else {
                            void this.store.sendQueuedPromptNow(row.item.id);
                          }
                        })
                      }
                    }

                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Text($r('app.string.common_edit'))
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                    }
                    .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                    .responseRegion({ x: 0, y: -4, width: '100%', height: OrbitTokens.HIT_COMPACT })
                    .padding({
                      left: OrbitTokens.SPACE_SM,
                      right: OrbitTokens.SPACE_SM,
                      top: OrbitTokens.SPACE_XS,
                      bottom: OrbitTokens.SPACE_XS
                    })
                    .borderRadius(OrbitTokens.RADIUS_SM)
                    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                    .hoverEffect(HoverEffect.Highlight)
                    .enabled(!this.store.isActiveQueueItemBusy(row.item.id))
                    .accessibilityText($r('app.string.composer_editQueuedAria'))
                    .onClick((): void => {
                      if (!this.store.isActiveQueueItemBusy(row.item.id)) {
                        void this.store.editQueuedPrompt(row.item.id);
                      }
                    })

                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      SymbolGlyph($r('sys.symbol.xmark'))
                        .fontSize(12)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.fgMuted])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    }
                    .width(OrbitTokens.CONTROL_PILL_MD)
                    .height(OrbitTokens.CONTROL_PILL_MD)
                    .responseRegion({
                      x: -2,
                      y: -4,
                      width: 36,
                      height: OrbitTokens.HIT_COMPACT
                    })
                    .padding(0)
                    .borderRadius(OrbitTokens.RADIUS_SM)
                    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                    .hoverEffect(HoverEffect.Highlight)
                    .enabled(!this.store.isActiveQueueItemBusy(row.item.id))
                    .accessibilityText($r('app.string.a11y_remove_queued_prompt'))
                    .onClick((): void => {
                      this.confirmRemoveQueuedPrompt(row.item.id);
                    })
                  }
                  .flexShrink(0)
                  .alignItems(VerticalAlign.Center)
                  .opacity(this.draggingQueuePrompt ? 0.45 : 1)
                  .animation(
                    OrbitTheme.resolveMotion(
                      OrbitTheme.MOTION_FAST,
                      this.store.shellStore.reducedMotion
                    )
                  )
                  .hitTestBehavior(
                    this.draggingQueuePrompt ? HitTestMode.None : HitTestMode.Default
                  )
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_XS,
                  top: OrbitTokens.SPACE_MICRO,
                  bottom: OrbitTokens.SPACE_MICRO
                })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .opacity(this.store.isActiveQueueItemBusy(row.item.id) ? 0.55 : 1)
                .alignItems(
                  this.expandedQueuedPromptId === row.item.id
                    ? VerticalAlign.Top
                    : VerticalAlign.Center
                )
              }
            },
            (row: QueuedPromptRowModel): string => row.key
          )
            .onMove(
              this.queuedPromptRows.length > 1 && !this.hasAnyBusyQueuedPrompt()
                ? (fromIndex: number, toIndex: number): void => {
                    this.draggingQueuePrompt = false;
                    if (this.hasAnyBusyQueuedPrompt()) {
                      return;
                    }
                    this.store.reorderQueuedPromptByIndex(fromIndex, toIndex);
                  }
                : undefined,
              {
                onDragStart: (_index: number): void => {
                  if (this.hasAnyBusyQueuedPrompt()) {
                    return;
                  }
                  this.draggingQueuePrompt = true;
                  this.store.triggerHapticPreset('action');
                },
                onMoveThrough: (_from: number, _to: number): void => {
                  this.store.triggerHapticPreset('selection');
                },
                onDrop: (_index: number): void => {
                  this.draggingQueuePrompt = false;
                }
              }
            )
        }
        .width('100%')
        .constraintSize({ maxHeight: 156 })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .onTouch((ev: TouchEvent): void => {
          if (this.draggingQueuePrompt && (ev.type === TouchType.Cancel || ev.type === TouchType.Up)) {
            this.draggingQueuePrompt = false;
          }
        })
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_LG)
      .clip(true)
      .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      .margin({ bottom: OrbitTokens.SPACE_SM })
      .onTouch((_ev: TouchEvent): void => {})
    }
  }

  @Builder
  private renderAttachmentAndContextStrip() {
    if (
      this.store.isStagingAttachment ||
      this.store.stagedAttachments.length > 0 ||
      this.store.composerBadges.length > 0 ||
      this.store.quotedSnippets.length > 0
    ) {
      Scroll(this.attachmentHScroller) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          if (this.store.isStagingAttachment) {
            Row() {
              OrbitSpinner({
                spinnerSize: 15,
                tone: 'secondary'
              })
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
            .justifyContent(FlexAlign.Center)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .backgroundColor(ORBIT_COLOR.subtleSurface)
            .accessibilityGroup(true)
            .accessibilityText($r('app.string.common_loading'))
          }

          ForEach(
            this.store.stagedAttachments,
            (att: ComposerAttachmentItem) => {
              if (att.isImage && att.localUri.length > 0) {
                Stack({ alignContent: Alignment.TopEnd }) {
                  Image(att.localUri)
                    .width(52)
                    .height(52)
                    .sourceSize({ width: 104, height: 104 })
                    .objectFit(ImageFit.Cover)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                    .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                    .accessibilityText($r('app.string.a11y_preview_item', att.filename))
                    .onClick((): void => {
                      this.store.openImageViewerModal(att.localUri, att.filename);
                    })
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    SymbolGlyph($r('sys.symbol.xmark'))
                      .fontSize(10)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontWeight(FontWeight.Medium)
                      .fontColor([$r('sys.color.font_on_primary')])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  }
                  .width(22)
                  .height(22)
                  .responseRegion({
                    x: -2,
                    y: -6,
                    width: 28,
                    height: 30
                  })
                  .padding(0)
                  .margin(2)
                  .backgroundColor(ORBIT_COLOR.overlayPillBg)
                  .accessibilityText($r('app.string.a11y_remove_item', att.filename))
                  .onClick((): void => {
                    this.store.removeStagedAttachment(att.id);
                  })
                }
                .width(52)
                .height(52)
              } else {
                Row({ space: 4 }) {
                  OrbitIcon({
                    icon: resolveSemanticFileSymbol(att.filename),
                    iconSize: 14,
                    iconColor: ORBIT_COLOR.iconSecondary
                  })
                  Text(att.filename)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .ellipsisMode(EllipsisMode.CENTER)
                    .constraintSize({ maxWidth: 140 })
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    SymbolGlyph($r('sys.symbol.xmark'))
                      .fontSize(11)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([ORBIT_COLOR.iconSecondary])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  }
                  .width(OrbitTokens.CONTROL_PILL_SM)
                  .height(OrbitTokens.CONTROL_PILL_SM)
                  .responseRegion({
                    x: -2,
                    y: -6,
                    width: 34,
                    height: OrbitTokens.HIT_COMPACT
                  })
                  .padding(0)
                  .backgroundColor(Color.Transparent)
                  .accessibilityText($r('app.string.a11y_remove_item', att.filename))
                  .onClick((): void => {
                    this.store.removeStagedAttachment(att.id);
                  })
                }
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_XS,
                  top: OrbitTokens.SPACE_MICRO,
                  bottom: OrbitTokens.SPACE_MICRO
                })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .alignItems(VerticalAlign.Center)
              }
            },
            (att: ComposerAttachmentItem): string => att.id
          )

          ForEach(
            this.store.composerBadges,
            (badge: PromptBadgeDto) => {
              Row({ space: OrbitTokens.SPACE_XS }) {
                OrbitIcon({
                  icon: this.badgeSymbol(badge.kind, badge.label),
                  iconSize: 14,
                  iconColor: ORBIT_COLOR.iconSecondary
                })
                Text(badge.label)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .ellipsisMode(EllipsisMode.CENTER)
                  .constraintSize({ maxWidth: 180 })
                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  SymbolGlyph($r('sys.symbol.xmark'))
                    .fontSize(11)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([ORBIT_COLOR.iconSecondary])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                }
                .width(OrbitTokens.CONTROL_PILL_SM)
                .height(OrbitTokens.CONTROL_PILL_SM)
                .responseRegion({
                  x: -2,
                  y: -6,
                  width: 34,
                  height: OrbitTokens.HIT_COMPACT
                })
                .padding(0)
                .backgroundColor(Color.Transparent)
                .accessibilityText($r('app.string.a11y_remove_item', badge.label))
                .onClick((): void => {
                  this.store.removeComposerBadge(badge.label);
                  this.store.triggerHapticPreset('selection');
                })
              }
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_XS,
                top: OrbitTokens.SPACE_MICRO,
                bottom: OrbitTokens.SPACE_MICRO
              })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .backgroundColor(ORBIT_COLOR.subtleSurface)
              .alignItems(VerticalAlign.Center)
            },
            (badge: PromptBadgeDto): string => `${badge.kind}_${badge.label}`
          )

          ForEach(
            this.store.quotedSnippets,
            (snip: QuotedDiffSnippet) => {
              Row({ space: OrbitTokens.SPACE_XS }) {
                SymbolGlyph($r('sys.symbol.quote'))
                  .fontSize(13)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.iconSecondary])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .flexShrink(0)
                Text(snip.lineLabel)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .ellipsisMode(EllipsisMode.CENTER)
                  .constraintSize({ maxWidth: 180 })
                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  SymbolGlyph($r('sys.symbol.xmark'))
                    .fontSize(11)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([ORBIT_COLOR.iconSecondary])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                }
                .width(OrbitTokens.CONTROL_PILL_SM)
                .height(OrbitTokens.CONTROL_PILL_SM)
                .responseRegion({
                  x: -2,
                  y: -6,
                  width: 34,
                  height: OrbitTokens.HIT_COMPACT
                })
                .padding(0)
                .backgroundColor(Color.Transparent)
                .accessibilityText($r('app.string.a11y_remove_item', snip.lineLabel))
                .onClick((): void => {
                  this.store.removeQuotedSnippet(snip.id);
                  this.store.triggerHapticPreset('selection');
                })
              }
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_XS,
                top: OrbitTokens.SPACE_MICRO,
                bottom: OrbitTokens.SPACE_MICRO
              })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .backgroundColor(ORBIT_COLOR.subtleSurface)
              .alignItems(VerticalAlign.Center)
            },
            (snip: QuotedDiffSnippet): string => snip.id
          )
        }
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
      }
      .align(Alignment.Start)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .onTouch((event: TouchEvent): void => {
        handleOrbitHorizontalScrollTouch(event, this.attachmentHScroller);
      })
      .onWillScroll(
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
          return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.attachmentHScroller);
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        handleOrbitHorizontalDidScroll(xOffset, scrollState);
      })
      .width('100%')
    }
  }

  private latestStageTurnAnchorSeq(): number | null {
    const turns = this.store.stageTurns;
    if (turns.length === 0) {
      return null;
    }
    return turns[turns.length - 1].anchorSeq;
  }

  private activePlanSessionKey(): string {
    return `${this.fleetStore.selectedHostId}::${this.store.selectedAgentId}`;
  }

  private syncPlanShelfLifecycle(isScopeSwitch: boolean): void {
    const sessionKey = this.activePlanSessionKey();
    if (isScopeSwitch || this.lastPlanShelfSessionKey !== sessionKey) {
      this.lastPlanShelfSessionKey = sessionKey;
      this.planShelfExpanded = false;
      this.planShelfAutoCollapsedKey = '';
      this.planShelfDismissedKey = '';
    }
    const st = evaluatePlanShelfState(
      this.store.stagePlanSteps,
      this.latestStageTurnAnchorSeq(),
      this.isActiveTurnBusy,
      '',
      this.hasActiveApprovalGate
    );
    if (st.total === 0) {
      return;
    }
    if (this.isActiveTurnBusy && !st.isFromPreviousTurn) {
      this.observedLivePlanSessions.add(sessionKey);
    }
    const shouldAutoCollapse = st.allSettled || !this.isActiveTurnBusy;
    if (shouldAutoCollapse && !st.isFromPreviousTurn) {
      if (!this.isActiveTurnBusy && !this.observedLivePlanSessions.has(sessionKey)) {
        this.planShelfDismissedKey = st.versionKey;
        this.planShelfAutoCollapsedKey = st.versionKey;
        return;
      }
      if (this.planShelfAutoCollapsedKey !== st.versionKey) {
        this.planShelfAutoCollapsedKey = st.versionKey;
        this.planShelfExpanded = false;
      }
    } else if (!shouldAutoCollapse && this.planShelfAutoCollapsedKey.length > 0) {
      this.planShelfAutoCollapsedKey = '';
    }
  }

  @Computed
  get planShelfSummary(): HarmonyPlanShelfState {
    return evaluatePlanShelfState(
      this.store.stagePlanSteps,
      this.latestStageTurnAnchorSeq(),
      this.isActiveTurnBusy,
      this.planShelfDismissedKey,
      this.hasActiveApprovalGate
    );
  }

  private formatVoiceClock(sec: number): string {
    const mins = Math.floor(sec / 60);
    const rem = sec % 60;
    return `${mins}:${rem.toString().padStart(2, '0')}`;
  }

  private planStepSymbol(status: string): Resource {
    if (status === 'completed') {
      return $r('sys.symbol.checkmark_circle');
    }
    if (status === 'failed') {
      return $r('sys.symbol.exclamationmark_circle');
    }
    if (status === 'waiting') {
      return $r('sys.symbol.clock');
    }
    if (status === 'paused') {
      return $r('sys.symbol.pause_circle');
    }
    if (status === 'skipped') {
      return $r('sys.symbol.minus');
    }
    return $r('sys.symbol.circle');
  }

  private planStepColor(status: string): ResourceColor {
    if (status === 'completed') {
      return ORBIT_COLOR.statusDirect;
    }
    if (status === 'failed') {
      return ORBIT_COLOR.statusDanger;
    }
    if (status === 'in_progress') {
      return ORBIT_COLOR.accentPrimary;
    }
    return ORBIT_COLOR.fgMuted;
  }

  @Builder
  private renderPlanProgressShelf() {
    if (this.planShelfSummary.visible) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            if (this.planShelfSummary.hasFailed) {
              SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
                .fontSize(14)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.statusDanger])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
            } else if (this.planShelfSummary.allSettled) {
              SymbolGlyph($r('sys.symbol.checkmark_circle'))
                .fontSize(14)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.statusDirect])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
            } else if (this.planShelfSummary.hasRunning && !this.planShelfExpanded) {
              OrbitSpinner({
                spinnerSize: 13,
                tone: 'secondary'
              })
            } else {
              SymbolGlyph($r('sys.symbol.list_checkmark'))
                .fontSize(14)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.iconSecondary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
            }

            Text($r('app.string.composer_plan_progress'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            Text(`${this.planShelfSummary.done}/${this.planShelfSummary.total}`)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted, FontWeight.Medium))
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .flexShrink(0)

            SymbolGlyph($r('sys.symbol.chevron_down'))
              .fontSize(12)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.fgMuted])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
              .rotate({ angle: this.planShelfExpanded ? 180 : 0 })
              .animation(
                OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.store.shellStore.reducedMotion)
              )
          }
          .layoutWeight(1)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: this.planShelfSummary.canDismiss ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityStateDescription(
            this.planShelfExpanded
              ? $r('app.string.a11y_state_expanded')
              : $r('app.string.a11y_state_collapsed')
          )
          .onClick((): void => {
            const nextExpanded = !this.planShelfExpanded;
            OrbitTheme.animateDisclosure(
              this.getUIContext(),
              this.store.shellStore.reducedMotion,
              (): void => {
                this.planShelfExpanded = nextExpanded;
              }
            );
            if (nextExpanded && this.goalShelfExpanded) {
              this.goalShelfExpanded = false;
              this.goalShelfCollapseSeq += 1;
            }
            this.syncComposerOverlayToStore();
            this.store.triggerHapticPreset('selection');
          })

          if (this.planShelfSummary.canDismiss) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(12)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .accessibilityLevel('no')
            }
            .width(28)
            .height(28)
            .padding(0)
            .margin({ right: OrbitTokens.SPACE_XS })
            .backgroundColor(Color.Transparent)
            .accessibilityText($r('app.string.plan_dismiss'))
            .onClick((): void => {
              this.planShelfDismissedKey = this.planShelfSummary.versionKey;
              this.planShelfExpanded = false;
              this.syncComposerOverlayToStore();
              this.store.triggerHapticPreset('selection');
            })
          }
        }
        .width('100%')
        .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
        .hoverEffect(HoverEffect.Highlight)
        .alignItems(VerticalAlign.Center)

        if (this.planShelfExpanded) {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Repeat<SessionPlanStepDto>(this.store.stagePlanSteps)
                .each((ri: RepeatItem<SessionPlanStepDto>) => {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row() {
                      if (ri.item.status === 'in_progress' && this.planShelfSummary.hasRunning) {
                        OrbitSpinner({
                          spinnerSize: 13,
                          tone: 'secondary'
                        })
                      } else {
                        SymbolGlyph(this.planStepSymbol(ri.item.status === 'in_progress' ? 'pending' : ri.item.status))
                          .fontSize(13)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([this.planStepColor(ri.item.status === 'in_progress' ? 'pending' : ri.item.status)])
                          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                          .flexShrink(0)
                      }
                    }
                    .padding({ top: 2 })
                    .flexShrink(0)

                    Text(
                      ri.item.status === 'in_progress' &&
                        this.planShelfSummary.hasRunning &&
                        ri.item.active_form !== undefined &&
                        ri.item.active_form !== null &&
                        ri.item.active_form.length > 0
                        ? ri.item.active_form
                        : ri.item.title
                    )
                      .attributeModifier(
                        orbitTextMeta(
                          ri.item.status === 'completed' || ri.item.status === 'skipped'
                            ? ORBIT_COLOR.fgMuted
                            : ORBIT_COLOR.fgPrimary,
                          ri.item.status === 'in_progress' && this.planShelfSummary.hasRunning
                            ? FontWeight.Medium
                            : FontWeight.Normal
                        )
                      )
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Top)
                })
                .key((step: SessionPlanStepDto): string => `plan_${step.id}`)
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: OrbitTokens.SPACE_SM })
          }
          .width('100%')
          .align(Alignment.TopStart)
          .constraintSize({ maxHeight: this.effectiveKeyboardHeightVp > 0 ? 124 : 200 })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .borderRadius(OrbitTokens.RADIUS_LG)
      .clip(true)
      .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      .margin({ bottom: OrbitTokens.SPACE_SM })
      .onTouch((_ev: TouchEvent): void => {})
    }
  }

  @Builder
  private renderInlineVoiceStrip() {
    if (this.store.isVoiceRecording) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Row()
          .width(8)
          .height(8)
          .borderRadius(4)
          .backgroundColor(ORBIT_COLOR.statusDanger)
          .flexShrink(0)

        Text(
          this.store.voiceInterimTranscript.length > 0
            ? this.store.voiceInterimTranscript
            : $r('app.string.composer_voice_listening')
        )
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Normal))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        Text(this.formatVoiceClock(this.store.voiceElapsedSeconds))
          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
          .fontFeature('"tnum" 1')
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .flexShrink(0)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(12)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.iconSecondary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.CONTROL_PILL_MD)
        .height(OrbitTokens.CONTROL_PILL_MD)
        .responseRegion({
          x: -4,
          y: -4,
          width: OrbitTokens.HIT_COMPACT,
          height: OrbitTokens.HIT_COMPACT
        })
        .padding(0)
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .hoverEffect(HoverEffect.Highlight)
        .accessibilityText($r('app.string.composer_voice_cancel'))
        .onClick((): void => {
          this.store.cancelVoiceDictation();
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .alignItems(VerticalAlign.Center)
    }
  }

  private inputPlaceholder(): ResourceStr {
    const directive = this.store.activeSlashDirective.trim().toLowerCase();
    if (directive === '/plan') {
      return $r('app.string.composer_plan_placeholder');
    }
    if (directive.length > 0) {
      return '';
    }
    return $r('app.string.composer_placeholder');
  }

  build() {
    // Use `space: 0` on the outer dock Column and attach `margin({ bottom: SPACE_SM })` only to
    // visible shelves so the mounted-but-empty `ComposerGoalShelf` never injects a phantom `8vp`
    // vertical gap above the Composer card.
    Column({ space: 0 }) {
      if (!this.shouldHideProgressShelves) {
        ComposerGoalShelf({
          forceCollapsed: this.hasActiveApprovalGate,
          collapseRequestSeq: this.goalShelfCollapseSeq,
          onExpandedChange: (expanded: boolean): void => {
            this.goalShelfExpanded = expanded;
            if (expanded && this.planShelfExpanded) {
              this.planShelfExpanded = false;
            }
            this.syncComposerOverlayToStore();
          }
        })
        this.renderPlanProgressShelf()
      }
      this.renderQueuedPromptsTray()
      this.renderAutocompletePopover()

      // Main Orbital Quiet Precision Docked Composer Card
      Column() {
        this.renderInlineVoiceStrip()
        this.renderAttachmentAndContextStrip()

        Row({ space: OrbitTokens.SPACE_XS }) {
          if (this.store.activeSlashDirective.length > 0) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                OrbitIcon({
                  icon: slashCommandSymbol(
                    this.store.activeSlashDirective.startsWith('/')
                      ? this.store.activeSlashDirective.substring(1)
                      : this.store.activeSlashDirective
                  ),
                  iconSize: 12,
                  iconColor: ORBIT_COLOR.iconSecondary
                })
                Text(this.store.activeSlashDirective)
                  .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .constraintSize({ maxWidth: 160 })
                SymbolGlyph($r('sys.symbol.xmark'))
                  .fontSize(10)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.fgMuted])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .flexShrink(0)
              }
              .alignItems(VerticalAlign.Center)
            }
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
              .responseRegion({ x: 0, y: -6, width: '100%', height: OrbitTokens.HIT_COMPACT })
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .margin({ left: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
              .backgroundColor(ORBIT_COLOR.subtleSurface)
              .accessibilityText(
                $r('app.string.a11y_remove_slash_directive', this.store.activeSlashDirective)
              )
              .onClick((): void => {
                this.store.clearSlashDirective();
              })
          }

          TextArea({
            placeholder: this.inputPlaceholder(),
            text: this.store.composerText,
            controller: this.textAreaController
          })
            .attributeModifier(
              orbitComposerArea(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.fgMuted)
            )
            .layoutWeight(1)
            .constraintSize({ minHeight: 34, maxHeight: 132 })
            .padding({
              left: this.store.activeSlashDirective.length > 0 ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_SM,
              bottom: OrbitTokens.SPACE_XS
            })
            .enableKeyboardOnFocus(false)
            .enterKeyType(this.store.enterToSend ? EnterKeyType.Send : EnterKeyType.NEW_LINE)
            .onFocus((): void => {
              this.isTextAreaFocused = true;
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.isTextAreaFocused = false;
              this.pressedCtrl = false;
              this.pressedMeta = false;
              this.store.shellStore.setTextInputFocused(false);
            })
            .onTextSelectionChange((selectionStart: number, selectionEnd: number): void => {
              this.caretState = reconcileComposerCaretOnSelection(
                this.caretState,
                selectionStart,
                selectionEnd,
                this.store.composerText.length
              );
              this.caretOffset = this.caretState.caretOffset;
              this.scheduleMentionRanking();
            })
            .onChange((val: string): void => {
              const prev = this.store.composerText;
              if (val !== prev) {
                this.dismissedTriggerToken = '';
              }
              this.lastSyncedTextSnapshot = val;
              this.store.composerText = val;
              if (val.trim().length === 0 && this.store.composerHasVoiceOrigin) {
                this.store.composerHasVoiceOrigin = false;
              }
              this.caretState = reconcileComposerCaretOnChange(
                this.caretState,
                prev.length,
                val.length
              );
              this.caretOffset = this.caretState.caretOffset;
              this.scheduleMentionRanking();
            })
            .onKeyEvent((event: KeyEvent): void => {
              this.handleTextAreaKeyEvent(event);
            })
            .onSubmit((enterKey: EnterKeyType, event?: SubmitEvent): void => {
              if (!shouldSubmitOnComposerEnterKey(enterKey)) {
                return;
              }
              this.handleComposerKeyboardSubmit(event);
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)

        // Bottom Control Bar (32vp visual controls on exact 40vp pitch with zero responseRegion overlap)
        Row({ space: OrbitTokens.SPACE_SM }) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.plus'))
              .fontSize(16)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.store.selectedHostId.length > 0
                  ? ORBIT_COLOR.iconSecondary
                  : ORBIT_COLOR.fgMuted
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .responseRegion({ x: -4, y: -4, width: OrbitTokens.HIT_COMPACT, height: OrbitTokens.HIT_COMPACT })
          .padding(0)
          .backgroundColor(Color.Transparent)
          .hoverEffect(HoverEffect.Highlight)
          .accessibilityText($r('app.string.a11y_attach_media_files'))
          .bindPopup(this.showAttachmentPopover, {
            builder: this.renderAttachmentPopover(),
            placement: Placement.TopLeft,
            enableArrow: false,
            targetSpace: OrbitTokens.SPACE_SM,
            radius: OrbitTokens.HEADER_MENU_RADIUS,
            shadow: ShadowStyle.OUTER_DEFAULT_MD,
            backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
            mask: true,
            autoCancel: true,
            focusable: true,
            onStateChange: (ev): void => {
              if (!ev.isVisible) {
                this.showAttachmentPopover = false;
              }
            }
          })
          .onClick((): void => {
            if (this.store.selectedHostId.length === 0) {
              this.store.showToastResource($r('app.string.composer_select_host_toast'), false);
              return;
            }
            this.store.triggerHapticPreset('selection');
            if (this.showAttachmentPopover) {
              this.clearDeferredPopupTimer();
              this.showAttachmentPopover = false;
              return;
            }
            this.runAfterKeyboardDismiss((): void => {
              this.showAttachmentPopover = true;
            });
          })

          // Model + Effort Trigger (shrink-wrapped to content width with fixed-width ghost anchor)
          Stack({ alignContent: Alignment.Start }) {
            Row()
              .width(124)
              .constraintSize({ maxWidth: '100%' })
              .height(OrbitTokens.HIT_COMPACT)
              .hitTestBehavior(HitTestMode.None)
              .bindPopup(this.store.showModelPickerSheet, {
                builder: this.buildModelPickerSheet(),
                placement: Placement.Top,
                enableArrow: false,
                targetSpace: OrbitTokens.SPACE_SM,
                radius: OrbitTokens.HEADER_MENU_RADIUS,
                shadow: ShadowStyle.OUTER_DEFAULT_MD,
                backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
                mask: true,
                autoCancel: true,
                focusable: true,
                onStateChange: (event): void => {
                  if (!event.isVisible) {
                    this.store.showModelPickerSheet = false;
                  }
                }
              })

            Button({ type: ButtonType.Normal, stateEffect: true }) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                OrbitProviderBrandIcon({ provider: this.store.composerProvider, iconSize: 14 })
                Text(this.modelTriggerSnapshot.modelLabel)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
                if (this.modelTriggerSnapshot.hasEffort) {
                  Text(this.modelTriggerSnapshot.effortShortLabel)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Normal))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minWidth: 22 })
                    .flexShrink(2)
                }
                SymbolGlyph($r('sys.symbol.chevron_down'))
                  .fontSize(11)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.fgMuted])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .flexShrink(0)
              }
              .constraintSize({ maxWidth: '100%' })
              .justifyContent(FlexAlign.Start)
              .alignItems(VerticalAlign.Center)
            }
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
            .hoverEffect(HoverEffect.Highlight)
            .accessibilityText(
              $r('app.string.a11y_model_selector', this.modelTriggerSnapshot.pillLabel)
            )
            .onClick((): void => {
              this.store.triggerHapticPreset('selection');
              if (this.store.showModelPickerSheet) {
                this.clearDeferredPopupTimer();
                this.store.showModelPickerSheet = false;
                return;
              }
              this.runAfterKeyboardDismiss((): void => {
                this.store.showModelPickerSheet = true;
                if (this.store.modelsForProvider(this.store.composerProvider).length === 0) {
                  this.store.refreshModelsAndQuotas(false);
                }
              });
            })
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .layoutWeight(1)
          .clip(true)

          // Fast Mode Toggle Button (Desktop parity: hidden for Gemini/Antigravity & unsupported models)
          if (this.modelTriggerSnapshot.supportsFastMode || this.store.composerFastMode) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph(
                this.store.composerFastMode
                  ? $r('sys.symbol.bolt_fill')
                  : $r('sys.symbol.bolt')
              )
                .fontSize(15)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([
                  this.store.composerFastMode
                    ? ORBIT_COLOR.accentPrimary
                    : ORBIT_COLOR.iconSecondary
                ])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .width(OrbitTokens.CONTROL_PILL_MD)
            .height(OrbitTokens.CONTROL_PILL_MD)
            .responseRegion({ x: -4, y: -4, width: OrbitTokens.HIT_COMPACT, height: OrbitTokens.HIT_COMPACT })
            .padding(0)
            .backgroundColor(
              this.store.composerFastMode
                ? ORBIT_COLOR.accentPrimarySoft
                : Color.Transparent
            )
            .hoverEffect(HoverEffect.Highlight)
            .accessibilitySelected(this.store.composerFastMode)
            .accessibilityText(
              this.store.composerFastMode
                ? $r('app.string.a11y_fast_mode_on')
                : $r('app.string.a11y_fast_mode_off')
            )
            .onClick((): void => {
              this.store.toggleFastMode();
            })
          }

          // Access Permissions Shield Button + Native Menu
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph(this.permissionModeSymbol(this.store.composerMode))
              .fontSize(15)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                normalizeModeSlug(this.store.composerMode) === 'full_access'
                  ? ORBIT_COLOR.statusWarning
                  : ORBIT_COLOR.iconSecondary
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .responseRegion({ x: -4, y: -4, width: OrbitTokens.HIT_COMPACT, height: OrbitTokens.HIT_COMPACT })
          .padding(0)
          .backgroundColor(Color.Transparent)
          .hoverEffect(HoverEffect.Highlight)
          .accessibilityText(
            $r(
              'app.string.a11y_access_permissions',
              formatModeLabel(normalizeModeSlug(this.store.composerMode))
            )
          )
          .bindMenu(
            this.renderPermissionModeMenu(),
            this.permissionMenuOptions()
          )

          // Persistent single stationary circular right action slot aligned with Desktop:
          // Voice Stop / Busy Empty Stop ■ / Busy Draft Send ↑ (long-press delivery & stop menu) / Idle Send ↑ / Voice Mic
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            if (
              (this.rightAction === 'send_idle' || this.rightAction === 'send_busy') &&
              this.store.isStagingAttachment
            ) {
              OrbitSpinner({
                spinnerSize: 13,
                tone: 'onAccent'
              })
            } else if (this.rightAction === 'stop' && this.interruptPending) {
              OrbitSpinner({
                spinnerSize: 13,
                tone: 'muted'
              })
            } else {
              SymbolGlyph(this.rightActionSymbol())
                .fontSize(this.rightActionIconSize())
                .minFontScale(1)
                .maxFontScale(1)
                .fontWeight(FontWeight.Medium)
                .fontColor([this.rightActionIconColor()])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .symbolEffect(
                  new ReplaceSymbolEffect(EffectScope.WHOLE),
                  this.store.shellStore.reducedMotion ? 0 : this.rightActionSymbolTrigger
                )
            }
          }
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .responseRegion({ x: -4, y: -8, width: 42, height: OrbitTokens.HIT_MIN })
          .padding(0)
          .backgroundColor(this.rightActionBgColor())
          .opacity(this.rightActionOpacity())
          .enabled(!(this.rightAction === 'stop' && this.interruptPending))
          .animation(
            OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.store.shellStore.reducedMotion)
          )
          .hoverEffect(HoverEffect.Highlight)
          .accessibilityText(this.rightActionA11yLabel())
          .attributeModifier(
            new OmniRightActionA11yDescModifier(
              this.rightAction === 'send_busy',
              (this.rightAction === 'send_idle' || this.rightAction === 'send_busy') &&
                this.isHostDisconnectedOrOffline
            )
          )
          .bindMenu(
            this.showSendBehaviorMenu && this.rightAction === 'send_busy',
            this.renderSendBehaviorMenu(),
            orbitNativeMenuOptions(Placement.TopRight, HapticFeedbackMode.DISABLED, (): void => {
              this.showSendBehaviorMenu = false;
            })
          )
          .onClick((): void => {
            this.handleRightActionClick();
          })
          .gesture(
            LongPressGesture({ repeat: false, duration: OrbitTokens.LONG_PRESS_DURATION_MS }).onAction((): void => {
              if (this.rightAction !== 'send_busy') {
                return;
              }
              if (this.store.isStagingAttachment) {
                this.store.showToastResource($r('app.string.composer_staging_wait_toast'), false);
                return;
              }
              this.store.triggerHapticPreset('action');
              this.showSendBehaviorMenu = true;
            })
          )
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 0, bottom: OrbitTokens.SPACE_XS })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .padding({ top: OrbitTokens.SPACE_XS })
      .borderRadius(OrbitTokens.RADIUS_XL)
      .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
      .onTouch((_ev: TouchEvent): void => {})
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        const h = Number(newArea.height);
        if (Number.isFinite(h) && h > 0) {
          const rounded = Math.ceil(h);
          if (Math.abs(rounded - this.lastMeasuredCardHeightVp) >= 1) {
            this.lastMeasuredCardHeightVp = rounded;
          }
          this.onComposerCardHeightChange(h);
        }
      })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(Color.Transparent)
    .hitTestBehavior(HitTestMode.Transparent)
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: OrbitTokens.SPACE_SM,
      bottom: resolveComposerOuterBottomPaddingVp(this.effectiveKeyboardHeightVp, this.store.safeBottomVp)
    })
  }
}
