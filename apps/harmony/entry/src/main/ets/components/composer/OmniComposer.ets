import { common } from '@kit.AbilityKit';
import { camera, cameraPicker } from '@kit.CameraKit';
import { picker } from '@kit.CoreFileKit';
import { KeyCode } from '@kit.InputKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import {
  ComposerAttachmentItem,
  MentionCandidateDto,
  PromptBadgeDto,
  QueuedPromptItem,
  QuotedDiffSnippet,
  SessionPlanStepDto,
  SlashCommandDto,
  formatModeLabel,
  normalizeModeSlug,
  slashCommandSymbol
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitComposerStore } from '../../model/stores/OrbitComposerStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { orbitLogWarn } from '../../model/OrbitLogger';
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
  dismissHarmonyKeyboard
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
  resolveHarmonyComposerRightAction
} from './ComposerDispatchLogic';
import {
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import { ComposerGoalShelf } from './ComposerGoalShelf';
import { ModelPickerSheet, OrbitProviderBrandIcon } from './ModelPickerSheet';

const MENTION_RANK_DEBOUNCE_MS: number = 80;
const MAX_QUEUED_IMAGE_THUMBS: number = 3;
const MAX_QUEUED_OTHER_BADGES: number = 2;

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
  icon: Resource | null;
}

interface ComposerModelTriggerSnapshot {
  modelLabel: string;
  effortLabel: string;
  pillLabel: string;
  supportsFastMode: boolean;
}

interface SlashCandidateRowModel {
  cmd: SlashCommandDto;
  cleanDescription: string;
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

interface PlanShelfSummary {
  completed: number;
  total: number;
  hasFailed: boolean;
  hasRunning: boolean;
  allCompleted: boolean;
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
  @Event onComposerCardHeightChange: (heightVp: number) => void = (_heightVp: number): void => {};

  @Local dismissedTriggerToken: string = '';
  @Local planShelfExpanded: boolean = false;
  @Local caretOffset: number = 0;
  @Local debouncedMentionCandidates: MentionCandidateDto[] = [];
  @Local showSendBehaviorMenu: boolean = false;
  @Local showAttachmentPopover: boolean = false;
  @Local draggingQueuePrompt: boolean = false;
  @Local private rightActionSymbolTrigger: number = 0;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private composerStore: OrbitComposerStore = OrbitHarmonyStore.getInstance().composerStore;
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  private mentionDebounceTimerId: number = -1;
  private mentionDebounceSeq: number = 0;
  private lastMentionQueryKey: string = '';
  private mentionCandidatesQueryKey: string = '';
  private lastRightActionSymbolKey: string = '';
  private caretState: ComposerCaretState = createInitialComposerCaretState();
  private readonly attachmentHScroller: Scroller = new Scroller();

  aboutToAppear(): void {
    this.lastRightActionSymbolKey = this.rightActionSymbolKey(this.rightAction);
  }

  aboutToDisappear(): void {
    this.clearMentionDebounceTimer();
    this.draggingQueuePrompt = false;
    this.store.setComposerOverlayState(false, null);
    this.store.flushComposerDraftNow();
  }

  private isAutocompletePopupShowing(): boolean {
    const trig = this.activeTrigger;
    if (trig === null) {
      return false;
    }
    if (trig.kind === 'slash') {
      return this.slashCandidates.length > 0;
    }
    return trig.kind === 'mention' && this.debouncedMentionCandidates.length > 0;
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
      this.dismissedTriggerToken = trig.rawToken;
      this.debouncedMentionCandidates = [];
      return true;
    }
    return false;
  }

  private syncComposerOverlayToStore(): void {
    const visible =
      this.showAttachmentPopover ||
      (this.showSendBehaviorMenu && this.rightAction === 'send_busy') ||
      this.isAutocompletePopupShowing();
    this.store.setComposerOverlayState(
      visible,
      visible ? (): boolean => this.dismissComposerOverlays() : null
    );
  }

  @Monitor('rightAction')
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
    this.syncComposerOverlayToStore();
  }

  @Monitor(
    'showAttachmentPopover',
    'showSendBehaviorMenu',
    'dismissedTriggerToken',
    'caretOffset',
    'debouncedMentionCandidates',
    'composerStore.text',
    'composerStore.slashDirective'
  )
  onComposerOverlayStateChanged(_mon: IMonitor): void {
    this.syncComposerOverlayToStore();
  }

  @Monitor('fleetStore.selectedHostId', 'store.selectedAgentId', 'store.activeCwd')
  onComposerScopeChanged(_mon: IMonitor): void {
    this.clearMentionDebounceTimer();
    this.mentionDebounceSeq += 1;
    this.lastMentionQueryKey = '';
    this.mentionCandidatesQueryKey = '';
    this.debouncedMentionCandidates = [];
    this.showAttachmentPopover = false;
    this.showSendBehaviorMenu = false;
    this.draggingQueuePrompt = false;
    this.store.setComposerOverlayState(false, null);
    try {
      this.attachmentHScroller.scrollEdge(Edge.Start);
    } catch (_err) {
      // Attachment strip scroller may not be attached when no chips are shown.
    }
    const len = this.store.composerText.length;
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
        effortLabel: '',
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
    const effortLabel = resolved !== null ? (resolved.selected_effort_label ?? '') : '';
    const pillLabel = effortLabel.length > 0 ? `${modelLabel} ${effortLabel}` : modelLabel;
    const supportsFastMode = this.store.providerModelSupportsFastMode(provider, model);
    return {
      modelLabel: modelLabel,
      effortLabel: effortLabel,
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
  get slashCandidateRows(): SlashCandidateRowModel[] {
    const cmds = this.slashCandidates;
    const out: SlashCandidateRowModel[] = [];
    for (let i = 0; i < cmds.length; i++) {
      const cmd = cmds[i];
      out.push({
        cmd: cmd,
        cleanDescription: cmd.description.replace(/`/g, '')
      });
    }
    return out;
  }

  private scheduleMentionRanking(): void {
    const trig = this.activeTrigger;
    if (trig === null || trig.kind !== 'mention') {
      this.clearMentionDebounceTimer();
      this.mentionDebounceSeq += 1;
      this.lastMentionQueryKey = '';
      this.mentionCandidatesQueryKey = '';
      if (this.debouncedMentionCandidates.length > 0) {
        this.debouncedMentionCandidates = [];
      }
      return;
    }
    const scopeHost = this.store.selectedHostId;
    const scopeCwd = this.store.activeCwd;
    const queryKey = `${scopeHost}::${scopeCwd}::${trig.query}`;
    if (queryKey === this.mentionCandidatesQueryKey && this.debouncedMentionCandidates.length > 0) {
      return;
    }
    // Immediately invalidate stale mention candidates when query or scope changes so no stale
    // candidate can be clicked inside the 80 ms debounce window (P1-11).
    if (this.mentionCandidatesQueryKey !== queryKey) {
      this.mentionCandidatesQueryKey = '';
      if (this.debouncedMentionCandidates.length > 0) {
        this.debouncedMentionCandidates = [];
      }
    }
    this.store.ensureWorkspaceFilesLoaded();
    this.clearMentionDebounceTimer();
    this.mentionDebounceSeq += 1;
    const expectedSeq = this.mentionDebounceSeq;
    const capturedQuery = trig.query;
    this.mentionDebounceTimerId = setTimeout(() => {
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
        this.debouncedMentionCandidates = [];
        return;
      }
      this.lastMentionQueryKey = queryKey;
      this.mentionCandidatesQueryKey = queryKey;
      this.debouncedMentionCandidates = this.store.rankMentionCandidates(capturedQuery, 40);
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

  private canSend(): boolean {
    return this.store.hasComposerDraftContent();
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
    if (action === 'send_busy' || action === 'send_idle') {
      return 'arrow_up';
    }
    return 'mic';
  }

  private rightActionSymbol(): Resource {
    const action = this.rightAction;
    if (action === 'voice_stop' || action === 'stop') {
      return $r('sys.symbol.square_fill');
    }
    if (action === 'send_busy' || action === 'send_idle') {
      return $r('sys.symbol.arrow_up');
    }
    return $r('sys.symbol.mic');
  }

  private rightActionIconSize(): number {
    const action = this.rightAction;
    if (action === 'voice_stop' || action === 'stop') {
      return 11;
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
    return $r('app.string.action_send');
  }

  private handleRightActionClick(): void {
    const action = this.rightAction;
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
      this.store.interruptCurrentAgent();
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
    this.store.submitComposerWithBehavior(
      behavior,
      undefined,
      this.store.composerHasVoiceOrigin
    );
  }

  private resolveQueuedBadgeIcon(kind: string): Resource | null {
    if (kind === 'skill') {
      return $r('app.media.ic_lucide_sparkles');
    }
    if (kind === 'command') {
      return $r('app.media.ic_lucide_terminal');
    }
    if (kind === 'folder') {
      return $r('app.media.ic_lucide_folder');
    }
    if (kind === 'pr') {
      return $r('app.media.ic_lucide_git_pull_request');
    }
    if (kind === 'web') {
      return $r('app.media.ic_lucide_globe');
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

  private async pickPhotos(): Promise<void> {
    const originHost = this.store.selectedHostId;
    const originAgent = this.store.selectedAgentId;
    const originCwd = this.store.activeCwd;
    try {
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = 4;
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const result = await photoPicker.select(opts);
      if (
        this.store.selectedHostId !== originHost ||
        this.store.selectedAgentId !== originAgent ||
        this.store.activeCwd !== originCwd
      ) {
        return;
      }
      const uris: string[] = result.photoUris;
      for (let i = 0; i < uris.length; i++) {
        await this.store.attachPhotoUri(uris[i]);
      }
    } catch (e) {
      orbitLogWarn('OrbitComposer', 'PhotoViewPicker error', e as Object);
    }
  }

  private async launchCamera(): Promise<void> {
    const originHost = this.store.selectedHostId;
    const originAgent = this.store.selectedAgentId;
    const originCwd = this.store.activeCwd;
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.Context;
      const profile: cameraPicker.PickerProfile = {
        cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK
      };
      const result = await cameraPicker.pick(hostCtx, [cameraPicker.PickerMediaType.PHOTO], profile);
      if (
        this.store.selectedHostId !== originHost ||
        this.store.selectedAgentId !== originAgent ||
        this.store.activeCwd !== originCwd
      ) {
        return;
      }
      if (result.resultCode === 0 && result.resultUri.length > 0) {
        await this.store.attachPhotoUri(result.resultUri);
      }
    } catch (e) {
      orbitLogWarn('OrbitComposer', 'cameraPicker error', e as Object);
    }
  }

  private async pickFiles(): Promise<void> {
    const originHost = this.store.selectedHostId;
    const originAgent = this.store.selectedAgentId;
    const originCwd = this.store.activeCwd;
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.Context;
      const docOpts = new picker.DocumentSelectOptions();
      docOpts.maxSelectNumber = 4;
      const docPicker = new picker.DocumentViewPicker(hostCtx);
      const uris: string[] = await docPicker.select(docOpts);
      if (
        this.store.selectedHostId !== originHost ||
        this.store.selectedAgentId !== originAgent ||
        this.store.activeCwd !== originCwd
      ) {
        return;
      }
      for (let i = 0; i < uris.length; i++) {
        await this.store.attachDocumentUri(uris[i]);
      }
    } catch (e) {
      orbitLogWarn('OrbitComposer', 'DocumentViewPicker error', e as Object);
    }
  }

  private pasteAuthorizedClipboardImage(): void {
    this.showAttachmentPopover = false;
    void this.store.pasteAuthorizedClipboardImageForActiveScope();
  }

  private candidateSymbol(candidate: MentionCandidateDto): Resource {
    if (candidate.kind === 'staged') {
      return $r('app.media.ic_lucide_git_compare_arrows');
    }
    if (candidate.kind === 'git_diff') {
      return $r('app.media.ic_lucide_file_diff');
    }
    if (candidate.kind === 'terminal') {
      return $r('app.media.ic_lucide_square_terminal');
    }
    return resolveSemanticFileSymbol(candidate.title);
  }

  private selectSlashCommand(cmd: SlashCommandDto, trig: CaretTriggerMatch): void {
    const text = this.store.composerText;
    const before = text.substring(0, trig.startIndex);
    const after = text.substring(trig.endIndex).trimStart();
    const cleaned = `${before}${after}`.trimStart();
    const nextCaret = cleaned.length;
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
    const nextText = `${before}${token} ${after}`;
    const nextCaret = before.length + token.length + 1;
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
    this.dismissedTriggerToken = '';
    this.debouncedMentionCandidates = [];
    if (candidate.kind === 'git_diff') {
      this.store.registerInlineMention(token, 'git_diff', '', false, 'Working Tree Diff');
    } else if (candidate.kind === 'staged') {
      this.store.registerInlineMention(token, 'git_diff', '', true, 'Staged Diff');
    } else if (candidate.kind === 'terminal') {
      this.store.registerInlineMention(token, 'terminal', '', false, 'Terminal');
    } else if (candidate.kind === 'file') {
      this.store.registerInlineMention(token, 'file', candidate.file_path, false, candidate.title);
    }
  }

  private badgeSymbol(kind: string, label: string): Resource {
    if (kind === 'image') {
      return $r('app.media.ic_lucide_file_image');
    }
    if (kind === 'staged') {
      return $r('app.media.ic_lucide_git_compare_arrows');
    }
    if (kind === 'diff' || kind === 'git_diff') {
      return $r('app.media.ic_lucide_file_diff');
    }
    if (kind === 'terminal') {
      return $r('app.media.ic_lucide_square_terminal');
    }
    if (kind === 'quote') {
      return $r('app.media.ic_lucide_quote');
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
      MenuItemGroup({
        header: () => {
          this.renderMenuHeader(
            this.store.isActiveAgentAwaitingPermission()
              ? $r('app.string.composer_delivery_waiting_queue')
              : $r('app.string.composer_delivery_header'),
            true
          );
        }
      }) {
        if (!this.store.isActiveAgentAwaitingPermission()) {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.arrow_right'),
              iconColor: ORBIT_COLOR.accentPrimary,
              label: $r('app.string.settings_send_steer'),
              labelInfo: $r('app.string.composer_delivery_steer_hint')
            });
          })
            .attributeModifier(orbitMenuCustomItem(false))
            .onClick((): void => {
              this.dispatchWithBehavior('steer');
            })
        }

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.arrow_up_to_line'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.settings_send_queue'),
            labelInfo: $r('app.string.composer_delivery_queue_hint')
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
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
            .onClick((): void => {
              this.showSendBehaviorMenu = false;
              this.store.interruptCurrentAgent();
            })
        }
      }
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderPermissionModeMenu() {
    Menu() {
      MenuItemGroup({
        header: () => {
          this.renderMenuHeader($r('app.string.composer_perm_header'), true);
        }
      }) {
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.security_shield'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.composer_perm_always_ask'),
            labelInfo: $r('app.string.composer_perm_always_ask_hint'),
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
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderAutocompletePopover() {
    if (
      this.activeTrigger !== null &&
      ((this.activeTrigger.kind === 'slash' && this.slashCandidateRows.length > 0) ||
        (this.activeTrigger.kind === 'mention' && this.debouncedMentionCandidates.length > 0))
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
          .constraintSize({ maxHeight: 232 })
          .cachedCount(8)
          .scrollBar(BarState.Off)
        } else {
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
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick((): void => {
                    const curTrig = this.activeTrigger;
                    if (curTrig === null || curTrig.kind !== 'mention') {
                      return;
                    }
                    const currentQueryKey = `${this.store.selectedHostId}::${this.store.activeCwd}::${curTrig.query}`;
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
          .constraintSize({ maxHeight: 232 })
          .cachedCount(8)
          .scrollBar(BarState.Off)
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
    }
  }

  @Builder
  private renderQueuedPromptsTray() {
    if (this.queuedPromptRows.length > 0) {
      Column() {
        List({ space: OrbitTokens.SPACE_MICRO }) {
          ForEach(
            this.queuedPromptRows,
            (row: QueuedPromptRowModel) => {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  // Left content: drag handle / reply icon, image thumbs, inline badges, prompt text
                  Row({ space: 6 }) {
                    OrbitIcon({
                      icon: this.queuedPromptRows.length > 1
                        ? $r('app.media.ic_lucide_grip_vertical')
                        : $r('app.media.ic_lucide_corner_down_right'),
                      iconSize: 13,
                      iconColor: this.queuedPromptRows.length > 1
                        ? ORBIT_COLOR.fgMuted
                        : ORBIT_COLOR.fgFaint
                    })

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
                                  icon: $r('app.media.ic_lucide_image'),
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
                        .maxLines(1)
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
                  .alignItems(VerticalAlign.Center)

                  // Right controls: flat Desktop-parity text buttons (Steer/Send + Edit + Remove)
                  Row({ space: OrbitTokens.SPACE_XS }) {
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
                      x: -4,
                      y: -4,
                      width: OrbitTokens.HIT_COMPACT,
                      height: OrbitTokens.HIT_COMPACT
                    })
                    .padding(0)
                    .borderRadius(OrbitTokens.RADIUS_SM)
                    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                    .hoverEffect(HoverEffect.Highlight)
                    .enabled(!this.store.isActiveQueueItemBusy(row.item.id))
                    .accessibilityText($r('app.string.a11y_remove_queued_prompt'))
                    .onClick((): void => {
                      if (!this.store.isActiveQueueItemBusy(row.item.id)) {
                        void this.store.removeQueuedPrompt(row.item.id);
                      }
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
                .alignItems(VerticalAlign.Center)
              }
            },
            (row: QueuedPromptRowModel): string => row.key
          )
            .onMove(
              this.queuedPromptRows.length > 1
                ? (fromIndex: number, toIndex: number): void => {
                    this.draggingQueuePrompt = false;
                    this.store.reorderQueuedPromptByIndex(fromIndex, toIndex);
                  }
                : undefined,
              {
                onDragStart: (_index: number): void => {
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
        .scrollBar(BarState.Off)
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
        Row({ space: OrbitTokens.SPACE_XS }) {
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
                    .objectFit(ImageFit.Cover)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                    .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                    .accessibilityText(`Preview ${att.filename}`)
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
                  .width(24)
                  .height(24)
                  .responseRegion({
                    x: -6,
                    y: -10,
                    width: OrbitTokens.HIT_COMPACT,
                    height: OrbitTokens.HIT_COMPACT
                  })
                  .padding(0)
                  .margin(2)
                  .backgroundColor(ORBIT_COLOR.overlayPillBg)
                  .accessibilityText(`Remove ${att.filename}`)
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
                    x: -6,
                    y: -6,
                    width: OrbitTokens.HIT_COMPACT,
                    height: OrbitTokens.HIT_COMPACT
                  })
                  .padding(0)
                  .backgroundColor(Color.Transparent)
                  .accessibilityText(`Remove ${att.filename}`)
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
                  x: -6,
                  y: -6,
                  width: OrbitTokens.HIT_COMPACT,
                  height: OrbitTokens.HIT_COMPACT
                })
                .padding(0)
                .backgroundColor(Color.Transparent)
                .accessibilityText(`Remove ${badge.label}`)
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
                  x: -6,
                  y: -6,
                  width: OrbitTokens.HIT_COMPACT,
                  height: OrbitTokens.HIT_COMPACT
                })
                .padding(0)
                .backgroundColor(Color.Transparent)
                .accessibilityText(`Remove ${snip.lineLabel}`)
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
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
          handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.attachmentHScroller);
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        handleOrbitHorizontalDidScroll(xOffset, scrollState);
      })
      .width('100%')
    }
  }

  @Computed
  get planShelfSummary(): PlanShelfSummary {
    const steps = this.store.stagePlanSteps;
    let completed = 0;
    let hasFailed = false;
    let hasRunning = false;
    for (let i = 0; i < steps.length; i++) {
      const status = steps[i].status;
      if (status === 'completed') {
        completed += 1;
      } else if (status === 'failed') {
        hasFailed = true;
      } else if (status === 'in_progress') {
        hasRunning = true;
      }
    }
    return {
      completed: completed,
      total: steps.length,
      hasFailed: hasFailed,
      hasRunning: hasRunning,
      allCompleted: steps.length > 0 && completed === steps.length
    };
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
    if (
      this.planShelfSummary.total > 0 &&
      this.store.stagePendingPlanApproval === null &&
      this.store.pendingPermissions.length === 0 &&
      this.store.pendingQuestions.length === 0
    ) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          if (this.planShelfSummary.hasFailed) {
            SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
              .fontSize(14)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.statusDanger])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
          } else if (this.planShelfSummary.allCompleted) {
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

          Text(`${this.planShelfSummary.completed}/${this.planShelfSummary.total}`)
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
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
        .hoverEffect(HoverEffect.Highlight)
        .alignItems(VerticalAlign.Center)
        .onClick((): void => {
          OrbitTheme.animateDisclosure(
            this.getUIContext(),
            this.store.shellStore.reducedMotion,
            (): void => {
              this.planShelfExpanded = !this.planShelfExpanded;
            }
          );
          this.store.triggerHapticPreset('selection');
        })

        if (this.planShelfExpanded) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            ForEach(
              this.store.stagePlanSteps,
              (step: SessionPlanStepDto) => {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  if (step.status === 'in_progress') {
                    OrbitSpinner({
                      spinnerSize: 13,
                      tone: 'secondary'
                    })
                  } else {
                    SymbolGlyph(this.planStepSymbol(step.status))
                      .fontSize(13)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([this.planStepColor(step.status)])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .flexShrink(0)
                  }
                  Text(
                    step.status === 'in_progress' &&
                      step.active_form !== undefined &&
                      step.active_form !== null &&
                      step.active_form.length > 0
                      ? step.active_form
                      : step.title
                  )
                    .attributeModifier(
                      orbitTextMeta(
                        step.status === 'completed'
                          ? ORBIT_COLOR.fgMuted
                          : ORBIT_COLOR.fgPrimary,
                        step.status === 'in_progress' ? FontWeight.Medium : FontWeight.Normal
                      )
                    )
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)
              },
              (step: SessionPlanStepDto): string => `plan_${step.id}_${step.status}_${step.updated_seq}`
            )
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: OrbitTokens.SPACE_SM })
          .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .borderRadius(OrbitTokens.RADIUS_LG)
      .clip(true)
      .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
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

  private hasComposerTopStrip(): boolean {
    return this.store.isVoiceRecording ||
      this.store.isStagingAttachment ||
      this.store.stagedAttachments.length > 0 ||
      this.store.composerBadges.length > 0 ||
      this.store.quotedSnippets.length > 0;
  }

  private inputPlaceholder(): ResourceStr {
    if (this.store.activeSlashDirective.length > 0) {
      return '';
    }
    return $r('app.string.composer_placeholder');
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      this.renderAutocompletePopover()
      ComposerGoalShelf()
      this.renderPlanProgressShelf()
      this.renderQueuedPromptsTray()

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
              .onClick((): void => {
                this.store.clearSlashDirective();
              })
          }

          TextArea({
            placeholder: this.inputPlaceholder(),
            text: this.store.composerText
          })
            .attributeModifier(
              orbitComposerArea(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.fgMuted)
            )
            .layoutWeight(1)
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxHeight: 132 })
            .padding({
              left: this.store.activeSlashDirective.length > 0 ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_SM,
              bottom: OrbitTokens.SPACE_SM
            })
            .enableKeyboardOnFocus(false)
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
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
              if (
                event.type === KeyType.Down &&
                event.keyCode === KeyCode.KEYCODE_DEL &&
                this.store.composerText.length === 0 &&
                this.store.activeSlashDirective.length > 0
              ) {
                this.store.clearSlashDirective();
              }
            })
        }
        .width('100%')
        .padding({ top: this.hasComposerTopStrip() ? 0 : OrbitTokens.SPACE_XS })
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
            dismissHarmonyKeyboard(this.getUIContext());
            this.showAttachmentPopover = !this.showAttachmentPopover;
            this.store.triggerHapticPreset('selection');
          })

          // Model + Effort Trigger with Fixed-Width Ghost Anchor
          Stack({ alignContent: Alignment.Start }) {
            Row()
              .width(148)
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
                if (this.modelTriggerSnapshot.effortLabel.length > 0) {
                  Text(this.modelTriggerSnapshot.effortLabel)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Normal))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .flexShrink(1)
                }
                SymbolGlyph($r('sys.symbol.chevron_down'))
                  .fontSize(11)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.fgMuted])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .flexShrink(0)
              }
              .width('100%')
              .justifyContent(FlexAlign.Start)
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
            .padding({
              left: OrbitTokens.SPACE_XS,
              right: OrbitTokens.SPACE_XS,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
            .hoverEffect(HoverEffect.Highlight)
            .accessibilityText(`Model: ${this.modelTriggerSnapshot.pillLabel}`)
            .onClick((): void => {
              dismissHarmonyKeyboard(this.getUIContext());
              this.store.triggerHapticPreset('selection');
              this.store.showModelPickerSheet = !this.store.showModelPickerSheet;
              if (
                this.store.showModelPickerSheet &&
                this.store.modelsForProvider(this.store.composerProvider).length === 0
              ) {
                this.store.refreshModelsAndQuotas(false);
              }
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
            orbitNativeMenuOptions(Placement.TopRight)
          )

          // Persistent single stationary circular right action slot aligned with Desktop:
          // Voice Stop / Busy Empty Stop ■ / Busy Draft Send ↑ (long-press delivery & stop menu) / Idle Send ↑ / Voice Mic
          Button({ type: ButtonType.Circle, stateEffect: true }) {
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
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .responseRegion({ x: -4, y: -4, width: OrbitTokens.HIT_COMPACT, height: OrbitTokens.HIT_COMPACT })
          .padding(0)
          .backgroundColor(this.rightActionBgColor())
          .animation(
            OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.store.shellStore.reducedMotion)
          )
          .hoverEffect(HoverEffect.Highlight)
          .accessibilityText(this.rightActionA11yLabel())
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
              this.store.triggerHapticPreset('action');
              this.showSendBehaviorMenu = true;
            })
          )
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_XS })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .padding({ top: OrbitTokens.SPACE_SM })
      .borderRadius(OrbitTokens.RADIUS_XL)
      .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        const h = Number(newArea.height);
        if (Number.isFinite(h) && h > 0) {
          this.onComposerCardHeightChange(h);
        }
      })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(Color.Transparent)
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: OrbitTokens.SPACE_SM,
      bottom: resolveComposerOuterBottomPaddingVp(this.store.keyboardHeightVp, this.store.safeBottomVp)
    })
  }
}
