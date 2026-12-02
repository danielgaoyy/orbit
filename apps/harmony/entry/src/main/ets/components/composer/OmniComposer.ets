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
  OrbitTokens,
  orbitCompactMenu,
  orbitComposerArea,
  orbitMenuCustomItem,
  orbitMenuHeaderItem,
  orbitSurface,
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
  createInitialComposerCaretState,
  detectActiveTriggerAtCaret,
  reconcileComposerCaretOnChange,
  reconcileComposerCaretOnSelection
} from './ComposerDispatchLogic';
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

@ComponentV2
export struct OmniComposer {
  @Local dismissedTriggerToken: string = '';
  @Local planShelfExpanded: boolean = false;
  @Local caretOffset: number = 0;
  @Local debouncedMentionCandidates: MentionCandidateDto[] = [];
  @Local showSendBehaviorMenu: boolean = false;
  @Local showAttachmentPopover: boolean = false;
  @Local draggingQueuePrompt: boolean = false;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private composerStore: OrbitComposerStore = OrbitHarmonyStore.getInstance().composerStore;
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  private mentionDebounceTimerId: number = -1;
  private mentionDebounceSeq: number = 0;
  private lastMentionQueryKey: string = '';
  private mentionCandidatesQueryKey: string = '';
  private caretState: ComposerCaretState = createInitialComposerCaretState();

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
      this.showSendBehaviorMenu ||
      this.isAutocompletePopupShowing();
    this.store.setComposerOverlayState(
      visible,
      visible ? (): boolean => this.dismissComposerOverlays() : null
    );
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
  get slashCandidates(): SlashCommandDto[] {
    const trig = this.activeTrigger;
    if (trig === null || trig.kind !== 'slash') {
      return [];
    }
    return this.store.filterSlashCommands(trig.query);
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

  private permissionModeIcon(mode: string): Resource {
    const slug = normalizeModeSlug(mode);
    if (slug === 'auto') {
      return $r('app.media.ic_lucide_shield_check');
    }
    if (slug === 'accept_edits') {
      return $r('app.media.ic_lucide_file_pen_line');
    }
    if (slug === 'full_access') {
      return $r('app.media.ic_lucide_shield_off');
    }
    return $r('app.media.ic_lucide_shield');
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

  private defaultBehaviorLabel(): string {
    if (this.store.isActiveAgentAwaitingPermission()) {
      return 'Queue';
    }
    if (this.store.activeTurnSendBehavior === 'steer') {
      return 'Steer';
    }
    if (this.store.activeTurnSendBehavior === 'interrupt') {
      return 'Interrupt';
    }
    return 'Queue';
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

  private queuedImageTotalCount(qItem: QueuedPromptItem): number {
    let count = 0;
    for (let i = 0; i < qItem.badges.length; i++) {
      if (qItem.badges[i].kind === 'image') {
        count += 1;
      }
    }
    return count;
  }

  private queuedImageThumbs(qItem: QueuedPromptItem): QueuedImageThumbModel[] {
    const imageBadges: PromptBadgeDto[] = [];
    for (let i = 0; i < qItem.badges.length; i++) {
      if (qItem.badges[i].kind === 'image') {
        imageBadges.push(qItem.badges[i]);
      }
    }
    const visibleCount = Math.min(imageBadges.length, MAX_QUEUED_IMAGE_THUMBS);
    const extraCount = Math.max(0, imageBadges.length - MAX_QUEUED_IMAGE_THUMBS);
    const out: QueuedImageThumbModel[] = [];
    for (let i = 0; i < visibleCount; i++) {
      const b = imageBadges[i];
      const badgePath = b.path !== undefined && b.path !== null ? b.path : '';
      out.push({
        key: `${qItem.id}_img_${i}_${badgePath}_${b.label}`,
        label: b.label,
        localUri: this.resolveQueuedImageLocalUri(qItem, b, i),
        overflowCount: i === visibleCount - 1 ? extraCount : 0
      });
    }
    return out;
  }

  private queuedOtherBadges(qItem: QueuedPromptItem): QueuedOtherBadgeModel[] {
    const out: QueuedOtherBadgeModel[] = [];
    for (let i = 0; i < qItem.badges.length; i++) {
      const b = qItem.badges[i];
      if (b.kind === 'image') {
        continue;
      }
      if (out.length >= MAX_QUEUED_OTHER_BADGES) {
        break;
      }
      out.push({
        key: `${qItem.id}_badge_${i}_${b.kind}_${b.label}`,
        kind: b.kind,
        label: b.label,
        icon: b.kind === 'slash'
          ? slashCommandSymbol(b.label.startsWith('/') ? b.label.substring(1) : b.label)
          : this.resolveQueuedBadgeIcon(b.kind)
      });
    }
    return out;
  }

  private queuedHiddenOtherCount(qItem: QueuedPromptItem): number {
    let totalOther = 0;
    for (let i = 0; i < qItem.badges.length; i++) {
      if (qItem.badges[i].kind !== 'image') {
        totalOther += 1;
      }
    }
    return Math.max(0, totalOther - MAX_QUEUED_OTHER_BADGES);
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
    this.store.composerText = cleaned;
    this.caretOffset = cleaned.length;
    this.dismissedTriggerToken = '';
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
    this.store.composerText = nextText;
    this.caretOffset = before.length + token.length + 1;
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
        Row({ space: OrbitTokens.SPACE_SM }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_image'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
          Text($r('app.string.composer_attach_photos'))
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Normal))
            .layoutWeight(1)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .height(OrbitTokens.MENU_ITEM_HEIGHT)
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .backgroundColor(Color.Transparent)
      .onClick(() => {
        this.showAttachmentPopover = false;
        void this.pickPhotos();
      })

      Button({ type: ButtonType.Normal, stateEffect: true }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_camera'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
          Text($r('app.string.composer_attach_camera'))
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Normal))
            .layoutWeight(1)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .height(OrbitTokens.MENU_ITEM_HEIGHT)
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .backgroundColor(Color.Transparent)
      .onClick(() => {
        this.showAttachmentPopover = false;
        void this.launchCamera();
      })

      Button({ type: ButtonType.Normal, stateEffect: true }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_paperclip'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
          Text($r('app.string.composer_attach_files'))
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Normal))
            .layoutWeight(1)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .height(OrbitTokens.MENU_ITEM_HEIGHT)
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .backgroundColor(Color.Transparent)
      .onClick(() => {
        this.showAttachmentPopover = false;
        void this.pickFiles();
      })

      Divider()
        .color(this.store.palette.hairline)
        .strokeWidth(OrbitTokens.HAIRLINE)
        .margin({
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_SM,
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD
        })

      Row() {
        PasteButton({
          icon: PasteIconStyle.LINES,
          text: PasteDescription.PASTE,
          buttonType: ButtonType.Capsule
        })
          .width('100%')
          .height(OrbitTokens.CONTROL_SM)
          .fontSize(OrbitTokens.FONT_SUBHEAD)
          .iconSize(15)
          .backgroundColor(this.store.palette.subtleSurface)
          .fontColor(this.store.palette.accentPrimary)
          .iconColor(this.store.palette.accentPrimary)
          .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
            if (result === PasteButtonOnClickResult.SUCCESS) {
              this.pasteAuthorizedClipboardImage();
            }
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_XS,
        right: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
    }
    .width(192)
    .padding(OrbitTokens.SPACE_XS)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? OrbitTokens.MENU_ICON_SIZE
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
        MenuItem(() => {
          this.renderMenuHeader(
            this.store.isActiveAgentAwaitingPermission()
              ? $r('app.string.composer_delivery_waiting_queue')
              : $r('app.string.composer_delivery_header'),
            true
          );
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        if (!this.store.isActiveAgentAwaitingPermission()) {
          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_arrow_right'),
              iconColor: this.store.palette.accentPrimary,
              label: $r('app.string.settings_send_steer'),
              labelInfo: $r('app.string.composer_delivery_steer_hint')
            });
          })
            .attributeModifier(orbitMenuCustomItem(false))
            .onClick(() => {
              this.dispatchWithBehavior('steer');
            })

          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_zap'),
              iconColor: this.store.palette.statusWarning,
              label: $r('app.string.settings_send_interrupt'),
              labelInfo: $r('app.string.composer_delivery_interrupt_hint')
            });
          })
            .attributeModifier(orbitMenuCustomItem(false))
            .onClick(() => {
              this.dispatchWithBehavior('interrupt');
            })
        }

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_arrow_up_to_line'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.settings_send_queue'),
            labelInfo: $r('app.string.composer_delivery_queue_hint')
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick(() => {
            this.dispatchWithBehavior('queue');
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderPermissionModeMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.composer_perm_header'), true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_shield'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.composer_perm_always_ask'),
            labelInfo: $r('app.string.composer_perm_always_ask_hint'),
            selected: normalizeModeSlug(this.store.composerMode) === 'default'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick(() => {
            this.store.setSessionMode('default');
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_shield_check'),
            iconColor: this.store.palette.accentPrimary,
            label: $r('app.string.settings_mode_auto'),
            labelInfo: $r('app.string.composer_perm_auto_hint'),
            selected: normalizeModeSlug(this.store.composerMode) === 'auto'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick(() => {
            this.store.setSessionMode('auto');
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_file_pen_line'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.settings_mode_accept_edits'),
            labelInfo: $r('app.string.composer_perm_accept_edits_hint'),
            selected: normalizeModeSlug(this.store.composerMode) === 'accept_edits'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick(() => {
            this.store.setSessionMode('accept_edits');
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_shield_off'),
            iconColor: this.store.palette.statusWarning,
            label: $r('app.string.settings_mode_full_access'),
            labelInfo: $r('app.string.composer_perm_full_access_hint'),
            selected: normalizeModeSlug(this.store.composerMode) === 'full_access'
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick(() => {
            this.store.setSessionMode('full_access');
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderAutocompletePopover() {
    if (this.activeTrigger !== null) {
      if (this.activeTrigger.kind === 'slash' && this.slashCandidates.length > 0) {
        Column() {
          List({ space: 0 }) {
            ForEach(
              this.slashCandidates,
              (cmd: SlashCommandDto) => {
                ListItem() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      OrbitIcon({
                        icon: slashCommandSymbol(cmd.id),
                        iconSize: 15,
                        iconColor: this.store.palette.iconSecondary
                      })
                      Text(cmd.command)
                        .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
                      Text(cmd.description.replace(/`/g, ''))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                  .backgroundColor(Color.Transparent)
                  .onClick(() => {
                    const curTrig = this.activeTrigger;
                    if (curTrig !== null) {
                      this.selectSlashCommand(cmd, curTrig);
                    }
                  })
                }
              },
              (cmd: SlashCommandDto): string => `slash_${cmd.id}`
            )
          }
          .width('100%')
          .constraintSize({ maxHeight: 232 })
          .scrollBar(BarState.Off)
        }
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .borderRadius(OrbitTokens.RADIUS_LG)
        .clip(true)
        .attributeModifier(
          orbitSurface(
            this.store.palette.listCard,
            this.store.palette.hairline,
            OrbitTokens.HAIRLINE,
            ShadowStyle.OUTER_DEFAULT_MD
          )
        )
      } else if (this.activeTrigger.kind === 'mention' && this.debouncedMentionCandidates.length > 0) {
        Column() {
          List({ space: 0 }) {
            ForEach(
              this.debouncedMentionCandidates,
              (cand: MentionCandidateDto) => {
                ListItem() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      OrbitIcon({
                        icon: this.candidateSymbol(cand),
                        iconSize: 15,
                        iconColor: this.store.palette.iconSecondary
                      })
                      Text(cand.title)
                        .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                      Text(cand.subtitle)
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                  .backgroundColor(Color.Transparent)
                  .onClick(() => {
                    const curTrig = this.activeTrigger;
                    if (curTrig === null || curTrig.kind !== 'mention') {
                      return;
                    }
                    const currentQueryKey = `${this.store.selectedHostId}::${this.store.activeCwd}::${curTrig.query}`;
                    if (this.mentionCandidatesQueryKey !== currentQueryKey) {
                      return;
                    }
                    this.selectMentionCandidate(cand, curTrig);
                  })
                }
              },
              (cand: MentionCandidateDto): string => cand.key
            )
          }
          .width('100%')
          .constraintSize({ maxHeight: 232 })
          .scrollBar(BarState.Off)
        }
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .borderRadius(OrbitTokens.RADIUS_LG)
        .clip(true)
        .attributeModifier(
          orbitSurface(
            this.store.palette.listCard,
            this.store.palette.hairline,
            OrbitTokens.HAIRLINE,
            ShadowStyle.OUTER_DEFAULT_MD
          )
        )
      }
    }
  }

  @Builder
  private renderQueuedPromptsTray() {
    if (this.store.activeQueuedPrompts.length > 0) {
      Column() {
        List({ space: OrbitTokens.SPACE_MICRO }) {
          ForEach(
            this.store.activeQueuedPrompts,
            (qItem: QueuedPromptItem) => {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  // Left content: drag handle / reply icon, image thumbs, inline badges, prompt text
                  Row({ space: 6 }) {
                    OrbitIcon({
                      icon: this.store.activeQueuedPrompts.length > 1
                        ? $r('app.media.ic_lucide_grip_vertical')
                        : $r('app.media.ic_lucide_corner_down_right'),
                      iconSize: 13,
                      iconColor: this.store.activeQueuedPrompts.length > 1
                        ? this.store.palette.fgMuted
                        : this.store.palette.fgFaint
                    })

                    if (this.queuedImageTotalCount(qItem) > 0) {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        ForEach(
                          this.queuedImageThumbs(qItem),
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
                                  iconColor: this.store.palette.fgMuted
                                })
                              }
                              if (thumb.overflowCount > 0) {
                                Row() {
                                  Text(`+${thumb.overflowCount}`)
                                    .fontFamily(OrbitTokens.FAMILY_MONO)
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
                                .backgroundColor('#8C000000')
                              }
                            }
                            .width(20)
                            .height(20)
                            .borderRadius(5)
                            .backgroundColor(this.store.palette.recessed)
                            .border({
                              width: OrbitTokens.HAIRLINE,
                              color: this.store.palette.borderDefault
                            })
                            .clip(true)
                          },
                          (thumb: QueuedImageThumbModel): string => thumb.key
                        )
                      }
                      .alignItems(VerticalAlign.Center)
                    }

                    ForEach(
                      this.queuedOtherBadges(qItem),
                      (badge: QueuedOtherBadgeModel) => {
                        if (badge.kind === 'slash') {
                          Row({ space: OrbitTokens.SPACE_XS }) {
                            if (badge.icon !== null) {
                              OrbitIcon({
                                icon: badge.icon,
                                iconSize: 11,
                                iconColor: this.store.palette.accentPrimary
                              })
                            }
                            Text(badge.label)
                              .attributeModifier(
                                orbitTextMono(this.store.palette.accentPrimary, FontWeight.Medium)
                              )
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          }
                          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                          .borderRadius(OrbitTokens.RADIUS_XS)
                          .backgroundColor(this.store.palette.accentPrimarySoft)
                          .alignItems(VerticalAlign.Center)
                        } else {
                          Row({ space: OrbitTokens.SPACE_XS }) {
                            if (badge.icon !== null) {
                              OrbitIcon({
                                icon: badge.icon,
                                iconSize: 12,
                                iconColor: this.store.palette.fgMuted
                              })
                            }
                            Text(badge.label)
                              .attributeModifier(orbitTextMono(this.store.palette.fgSecondary))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .constraintSize({
                                maxWidth: qItem.displayPrompt.trim().length > 0 ? 112 : 160
                              })
                          }
                          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                          .borderRadius(OrbitTokens.RADIUS_XS)
                          .backgroundColor(this.store.palette.recessed)
                          .alignItems(VerticalAlign.Center)
                        }
                      },
                      (badge: QueuedOtherBadgeModel): string => badge.key
                    )

                    if (this.queuedHiddenOtherCount(qItem) > 0) {
                      Text(`+${this.queuedHiddenOtherCount(qItem)}`)
                        .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(OrbitTokens.RADIUS_XS)
                        .backgroundColor(this.store.palette.recessed)
                    }

                    if (qItem.displayPrompt.trim().length > 0) {
                      Text(qItem.displayPrompt.trim())
                        .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ minWidth: 48 })
                        .layoutWeight(1)
                    } else if (
                      this.queuedOtherBadges(qItem).length === 0 &&
                      this.queuedImageTotalCount(qItem) > 0
                    ) {
                      Text(
                        this.queuedImageTotalCount(qItem) === 1
                          ? $r('app.string.composer_imageCountOne')
                          : $r('app.string.composer_imageCountMany', this.queuedImageTotalCount(qItem))
                      )
                        .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ minWidth: 48 })
                        .layoutWeight(1)
                    }
                  }
                  .layoutWeight(1)
                  .alignItems(VerticalAlign.Center)

                  // Right controls: flat Desktop-parity text buttons (Steer/Send + Edit + Remove)
                  Row({ space: OrbitTokens.SPACE_MICRO }) {
                    if (!this.store.isCurrentSessionPersonalAgent()) {
                      // Never allow Send/Steer while waiting on a pending permission or question (P0-2),
                      // or on an older v4 daemon that does not advertise `supports_safe_queue_flush` (P0-A).
                      if (this.store.isActiveAgentAwaitingPermission()) {
                        Text($r('app.string.composer_queue_waiting'))
                          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                      } else if (!this.store.canSafelyFlushActiveQueuedPrompt()) {
                        Text($r('app.string.stage_delivery_queued'))
                          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                      } else {
                        Button({ type: ButtonType.Normal, stateEffect: true }) {
                          Text(
                            this.store.isActiveAgentRunning()
                              ? $r('app.string.composer_steerAction')
                              : $r('app.string.action_send')
                          )
                            .attributeModifier(
                              orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium)
                            )
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        .height(OrbitTokens.CONTROL_PILL_SM)
                        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                        .borderRadius(6)
                        .backgroundColor(Color.Transparent)
                        .enabled(!this.store.isActiveQueueItemBusy(qItem.id))
                        .onClick(() => {
                          if (this.store.isActiveQueueItemBusy(qItem.id)) {
                            return;
                          }
                          if (this.store.isActiveAgentRunning()) {
                            void this.store.steerQueuedPromptNow(qItem.id);
                          } else {
                            void this.store.sendQueuedPromptNow(qItem.id);
                          }
                        })
                      }
                    }

                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Text($r('app.string.common_edit'))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    }
                    .height(OrbitTokens.CONTROL_PILL_SM)
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                    .borderRadius(6)
                    .backgroundColor(Color.Transparent)
                    .enabled(!this.store.isActiveQueueItemBusy(qItem.id))
                    .accessibilityText($r('app.string.composer_editQueuedAria'))
                    .onClick(() => {
                      if (!this.store.isActiveQueueItemBusy(qItem.id)) {
                        void this.store.editQueuedPrompt(qItem.id);
                      }
                    })

                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      OrbitIcon({
                        icon: $r('app.media.ic_lucide_x'),
                        iconSize: 13,
                        iconColor: this.store.palette.fgMuted
                      })
                    }
                    .width(OrbitTokens.CONTROL_PILL_SM)
                    .height(OrbitTokens.CONTROL_PILL_SM)
                    .padding(0)
                    .borderRadius(6)
                    .backgroundColor(Color.Transparent)
                    .enabled(!this.store.isActiveQueueItemBusy(qItem.id))
                    .accessibilityText($r('app.string.a11y_remove_queued_prompt'))
                    .onClick(() => {
                      if (!this.store.isActiveQueueItemBusy(qItem.id)) {
                        void this.store.removeQueuedPrompt(qItem.id);
                      }
                    })
                  }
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
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_XS,
                  top: 0,
                  bottom: 0
                })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .alignItems(VerticalAlign.Center)
              }
            },
            (qItem: QueuedPromptItem): string => qItem.id
          )
            .onMove(
              this.store.activeQueuedPrompts.length > 1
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
        .onTouch((ev: TouchEvent) => {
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
      Scroll() {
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
            .backgroundColor(this.store.palette.subtleSurface)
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
                    .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                    .accessibilityText(`Preview ${att.filename}`)
                    .onClick(() => {
                      this.store.openImageViewerModal(att.localUri, att.filename);
                    })
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    OrbitIcon({
                      icon: $r('app.media.ic_lucide_x'),
                      iconSize: 10,
                      iconColor: $r('sys.color.font_on_primary')
                    })
                  }
                  .width(22)
                  .height(22)
                  .padding(0)
                  .margin(2)
                  .backgroundColor(this.store.palette.overlayPillBg)
                  .accessibilityText(`Remove ${att.filename}`)
                  .onClick(() => {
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
                    iconColor: this.store.palette.iconSecondary
                  })
                  Text(att.filename)
                    .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: 140 })
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    OrbitIcon({
                      icon: $r('app.media.ic_lucide_x'),
                      iconSize: 11,
                      iconColor: this.store.palette.iconSecondary
                    })
                  }
                  .width(28)
                  .height(28)
                  .padding(0)
                  .backgroundColor(Color.Transparent)
                  .accessibilityText(`Remove ${att.filename}`)
                  .onClick(() => {
                    this.store.removeStagedAttachment(att.id);
                  })
                }
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_XS })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .backgroundColor(this.store.palette.subtleSurface)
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
                  iconColor: this.store.palette.iconSecondary
                })
                Text(badge.label)
                  .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  OrbitIcon({
                    icon: $r('app.media.ic_lucide_x'),
                    iconSize: 11,
                    iconColor: this.store.palette.iconSecondary
                  })
                }
                .width(OrbitTokens.CONTROL_PILL_SM)
                .height(OrbitTokens.CONTROL_PILL_SM)
                .padding(0)
                .backgroundColor(Color.Transparent)
                .accessibilityText(`Remove ${badge.label}`)
                .onClick(() => {
                  this.store.removeComposerBadge(badge.label);
                })
              }
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_XS })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .backgroundColor(this.store.palette.subtleSurface)
              .alignItems(VerticalAlign.Center)
            },
            (badge: PromptBadgeDto): string => `${badge.kind}_${badge.label}`
          )

          ForEach(
            this.store.quotedSnippets,
            (snip: QuotedDiffSnippet) => {
              Row({ space: OrbitTokens.SPACE_XS }) {
                OrbitIcon({
                  icon: $r('app.media.ic_lucide_quote'),
                  iconSize: 13,
                  iconColor: this.store.palette.iconSecondary
                })
                Text(snip.lineLabel)
                  .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  OrbitIcon({
                    icon: $r('app.media.ic_lucide_x'),
                    iconSize: 11,
                    iconColor: this.store.palette.iconSecondary
                  })
                }
                .width(OrbitTokens.CONTROL_PILL_SM)
                .height(OrbitTokens.CONTROL_PILL_SM)
                .padding(0)
                .backgroundColor(Color.Transparent)
                .accessibilityText(`Remove ${snip.lineLabel}`)
                .onClick(() => {
                  this.store.removeQuotedSnippet(snip.id);
                })
              }
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_XS })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .backgroundColor(this.store.palette.subtleSurface)
              .alignItems(VerticalAlign.Center)
            },
            (snip: QuotedDiffSnippet): string => snip.id
          )
        }
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: 0,
          bottom: OrbitTokens.SPACE_XS
        })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
    }
  }

  private completedPlanCount(): number {
    let done = 0;
    for (let i = 0; i < this.store.stagePlanSteps.length; i++) {
      if (this.store.stagePlanSteps[i].status === 'completed') {
        done += 1;
      }
    }
    return done;
  }

  private formatVoiceClock(sec: number): string {
    const mins = Math.floor(sec / 60);
    const rem = sec % 60;
    return `${mins}:${rem.toString().padStart(2, '0')}`;
  }

  private planHasFailedStep(): boolean {
    const steps = this.store.stagePlanSteps;
    for (let i = 0; i < steps.length; i++) {
      if (steps[i].status === 'failed') {
        return true;
      }
    }
    return false;
  }

  private planHasRunningStep(): boolean {
    const steps = this.store.stagePlanSteps;
    for (let i = 0; i < steps.length; i++) {
      if (steps[i].status === 'in_progress') {
        return true;
      }
    }
    return false;
  }

  private planAllCompleted(): boolean {
    const steps = this.store.stagePlanSteps;
    return steps.length > 0 && this.completedPlanCount() === steps.length;
  }

  private planStepSymbol(status: string): Resource {
    if (status === 'completed') {
      return $r('app.media.ic_lucide_circle_check');
    }
    if (status === 'failed') {
      return $r('app.media.ic_lucide_circle_alert');
    }
    if (status === 'waiting') {
      return $r('app.media.ic_lucide_clock');
    }
    if (status === 'paused') {
      return $r('app.media.ic_lucide_circle_pause');
    }
    if (status === 'skipped') {
      return $r('app.media.ic_lucide_minus');
    }
    return $r('app.media.ic_lucide_circle');
  }

  private planStepColor(status: string): ResourceColor {
    if (status === 'completed') {
      return this.store.palette.statusDirect;
    }
    if (status === 'failed') {
      return this.store.palette.statusDanger;
    }
    if (status === 'in_progress') {
      return this.store.palette.accentPrimary;
    }
    return this.store.palette.fgMuted;
  }

  @Builder
  private renderPlanProgressShelf() {
    if (
      this.store.stagePlanSteps.length > 0 &&
      this.store.stagePendingPlanApproval === null &&
      this.store.pendingPermissions.length === 0 &&
      this.store.pendingQuestions.length === 0
    ) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          if (this.planHasFailedStep()) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_circle_alert'),
              iconSize: 14,
              iconColor: this.store.palette.statusDanger
            })
          } else if (this.planAllCompleted()) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_circle_check'),
              iconSize: 14,
              iconColor: this.store.palette.statusDirect
            })
          } else if (this.planHasRunningStep() && !this.planShelfExpanded) {
            OrbitSpinner({
              spinnerSize: 13,
              tone: 'secondary'
            })
          } else {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_list_todo'),
              iconSize: 14,
              iconColor: this.store.palette.iconSecondary
            })
          }

          Text($r('app.string.composer_plan_progress'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
            .layoutWeight(1)

          Text(`${this.completedPlanCount()}/${this.store.stagePlanSteps.length}`)
            .attributeModifier(orbitTextMono(this.store.palette.fgMuted, FontWeight.Medium))

          OrbitIcon({
            icon: $r('app.media.ic_lucide_chevron_down'),
            iconSize: 13,
            iconColor: this.store.palette.fgMuted
          })
            .rotate({ angle: this.planShelfExpanded ? 180 : 0 })
            .animation(
              OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.store.shellStore.reducedMotion)
            )
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          OrbitTheme.animateDisclosure(
            this.getUIContext(),
            this.store.shellStore.reducedMotion,
            () => {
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
                    OrbitIcon({
                      icon: this.planStepSymbol(step.status),
                      iconSize: 13,
                      iconColor: this.planStepColor(step.status)
                    })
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
                          ? this.store.palette.fgMuted
                          : this.store.palette.fgPrimary,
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
          .backgroundColor(this.store.palette.statusDanger)

        Text(
          this.store.voiceInterimTranscript.length > 0
            ? this.store.voiceInterimTranscript
            : $r('app.string.composer_voice_listening')
        )
          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Normal))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        Text(this.formatVoiceClock(this.store.voiceElapsedSeconds))
          .attributeModifier(orbitTextMono(this.store.palette.fgMuted))

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_x'),
            iconSize: 13,
            iconColor: this.store.palette.iconSecondary
          })
        }
        .width(32)
        .height(32)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.composer_voice_cancel'))
        .onClick(() => {
          this.store.cancelVoiceDictation();
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_SM,
        top: 0,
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
                  iconColor: this.store.palette.iconSecondary
                })
                Text(this.store.activeSlashDirective)
                  .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
              }
              .alignItems(VerticalAlign.Center)
            }
              .height(26)
              .padding({ left: 10, right: 10 })
              .margin({ left: OrbitTokens.SPACE_MD })
              .backgroundColor(this.store.palette.subtleSurface)
              .onClick(() => {
                this.store.clearSlashDirective();
              })
          }

          TextArea({
            placeholder: this.inputPlaceholder(),
            text: this.store.composerText
          })
            .attributeModifier(
              orbitComposerArea(this.store.palette.fgPrimary, this.store.palette.fgMuted)
            )
            .layoutWeight(1)
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxHeight: 132 })
            .padding({
              left: this.store.activeSlashDirective.length > 0 ? OrbitTokens.SPACE_XS : 14,
              right: 14,
              top: OrbitTokens.SPACE_SM,
              bottom: OrbitTokens.SPACE_SM
            })
            .enableKeyboardOnFocus(false)
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onTextSelectionChange((selectionStart: number, selectionEnd: number) => {
              this.caretState = reconcileComposerCaretOnSelection(
                this.caretState,
                selectionStart,
                selectionEnd,
                this.store.composerText.length
              );
              this.caretOffset = this.caretState.caretOffset;
              this.scheduleMentionRanking();
            })
            .onChange((val: string) => {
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
            .onKeyEvent((event: KeyEvent) => {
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
        .alignItems(VerticalAlign.Center)

        // Bottom Control Bar (unified 32vp visual controls with expanded touch hit-regions)
        Row({ space: OrbitTokens.SPACE_XS }) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_plus'),
              iconSize: 15,
              iconColor: this.store.selectedHostId.length > 0
                ? this.store.palette.iconSecondary
                : this.store.palette.fgMuted
            })
          }
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .responseRegion({ x: -4, y: -4, width: 40, height: 40 })
          .padding(0)
          .backgroundColor(Color.Transparent)
          .accessibilityText($r('app.string.a11y_attach_media_files'))
          .bindPopup(this.showAttachmentPopover, {
            builder: this.renderAttachmentPopover(),
            placement: Placement.TopLeft,
            enableArrow: true,
            targetSpace: OrbitTokens.SPACE_SM,
            radius: 12,
            shadow: ShadowStyle.OUTER_DEFAULT_MD,
            popupColor: this.store.palette.listCard,
            autoCancel: true,
            onStateChange: (ev) => {
              if (!ev.isVisible) {
                this.showAttachmentPopover = false;
              }
            }
          })
          .onClick(() => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.showAttachmentPopover = !this.showAttachmentPopover;
            this.store.triggerHapticPreset('selection');
          })

          // Model + Effort Trigger with Fixed-Width Ghost Anchor
          Stack({ alignContent: Alignment.Start }) {
            Row()
              .width(148)
              .constraintSize({ maxWidth: '100%' })
              .height(OrbitTokens.CONTROL_PILL_MD)
              .hitTestBehavior(HitTestMode.None)
              .bindPopup(this.store.showModelPickerSheet, {
                builder: this.buildModelPickerSheet(),
                placement: Placement.Top,
                enableArrow: true,
                arrowPointPosition: ArrowPointPosition.CENTER,
                targetSpace: OrbitTokens.SPACE_SM,
                radius: 12,
                shadow: ShadowStyle.OUTER_DEFAULT_MD,
                backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
                popupColor: this.store.palette.listCard,
                mask: true,
                autoCancel: true,
                focusable: true,
                onStateChange: (event) => {
                  if (!event.isVisible) {
                    this.store.showModelPickerSheet = false;
                  }
                }
              })

            Button({ type: ButtonType.Normal, stateEffect: true }) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                OrbitProviderBrandIcon({ provider: this.store.composerProvider, iconSize: 14 })
                Text(this.store.currentModelDisplayLabel())
                  .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
                if (this.store.currentEffortDisplayLabel().length > 0) {
                  Text(this.store.currentEffortDisplayLabel())
                    .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Normal))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .flexShrink(1)
                }
                OrbitIcon({
                  icon: $r('app.media.ic_lucide_chevron_down'),
                  iconSize: 11,
                  iconColor: this.store.palette.fgMuted
                })
              }
              .width('100%')
              .justifyContent(FlexAlign.Start)
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD, maxWidth: '100%' })
            .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .backgroundColor(Color.Transparent)
            .accessibilityText(`Model: ${this.store.currentModelPillLabel()}`)
            .onClick(() => {
              dismissHarmonyKeyboard(this.getUIContext());
              this.store.triggerHaptic('selection');
              this.store.showModelPickerSheet = !this.store.showModelPickerSheet;
              if (
                this.store.showModelPickerSheet &&
                this.store.modelsForProvider(this.store.composerProvider).length === 0
              ) {
                this.store.refreshModelsAndQuotas(false);
              }
            })
          }
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
          .layoutWeight(1)
          .clip(true)

          // Fast Mode Toggle Button (Desktop parity: hidden for Gemini/Antigravity & unsupported models)
          if (this.store.currentModelSupportsFastMode() || this.store.composerFastMode) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_zap'),
                iconSize: 14,
                iconColor: this.store.composerFastMode
                  ? this.store.palette.accentPrimary
                  : this.store.palette.iconSecondary
              })
            }
            .width(OrbitTokens.CONTROL_PILL_MD)
            .height(OrbitTokens.CONTROL_PILL_MD)
            .responseRegion({ x: -4, y: -4, width: 40, height: 40 })
            .padding(0)
            .backgroundColor(
              this.store.composerFastMode
                ? this.store.palette.accentPrimarySoft
                : Color.Transparent
            )
            .accessibilityText(
              this.store.composerFastMode
                ? $r('app.string.a11y_fast_mode_on')
                : $r('app.string.a11y_fast_mode_off')
            )
            .onClick(() => {
              this.store.toggleFastMode();
            })
          }

          // Access Permissions Shield Button + Native Menu
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            OrbitIcon({
              icon: this.permissionModeIcon(this.store.composerMode),
              iconSize: 14,
              iconColor: normalizeModeSlug(this.store.composerMode) === 'full_access'
                ? this.store.palette.statusWarning
                : this.store.palette.iconSecondary
            })
          }
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .responseRegion({ x: -4, y: -4, width: 40, height: 40 })
          .padding(0)
          .backgroundColor(Color.Transparent)
          .accessibilityText(
            $r(
              'app.string.a11y_access_permissions',
              formatModeLabel(normalizeModeSlug(this.store.composerMode))
            )
          )
          .bindMenu(this.renderPermissionModeMenu())

          // Right Action Control (Voice / Stop / Queue-Steer-Interrupt long-press / Send)
          if (this.store.isVoiceRecording) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              Row()
                .width(10)
                .height(10)
                .borderRadius(2.5)
                .backgroundColor(this.store.palette.onAccent)
            }
            .width(OrbitTokens.CONTROL_PILL_MD)
            .height(OrbitTokens.CONTROL_PILL_MD)
            .responseRegion({ x: -4, y: -4, width: 40, height: 40 })
            .padding(0)
            .backgroundColor(this.store.palette.accentPrimaryFill)
            .accessibilityText($r('app.string.composer_voice_stop'))
            .onClick(() => {
              this.store.finishVoiceDictation();
            })
          } else if (this.isAgentBusy()) {
            if (this.canSend()) {
              Row({ space: 2 }) {
                if (this.store.isActiveAgentRunning()) {
                  Button({ type: ButtonType.Capsule, stateEffect: true }) {
                    Row({ space: 4 }) {
                      OrbitIcon({
                        icon: $r('app.media.ic_lucide_circle_stop'),
                        iconSize: 13,
                        iconColor: this.store.palette.statusDanger
                      })
                      Text($r('app.string.action_stop'))
                        .attributeModifier(orbitTextMeta(this.store.palette.statusDanger, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    }
                  }
                  .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                  .padding({ left: 6, right: 6 })
                  .backgroundColor(Color.Transparent)
                  .accessibilityText($r('app.string.a11y_stop_agent'))
                  .onClick(() => {
                    this.store.interruptCurrentAgent();
                  })
                }

                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  OrbitIcon({
                    icon: !this.store.isActiveAgentAwaitingPermission() &&
                      this.store.activeTurnSendBehavior === 'steer'
                      ? $r('app.media.ic_lucide_arrow_right')
                      : $r('app.media.ic_lucide_arrow_up_to_line'),
                    iconSize: 14,
                    iconColor: this.store.palette.onAccent
                  })
                }
                .width(OrbitTokens.CONTROL_PILL_MD)
                .height(OrbitTokens.CONTROL_PILL_MD)
                .responseRegion({ x: -4, y: -4, width: 40, height: 40 })
                .padding(0)
                .backgroundColor(this.store.palette.accentPrimaryFill)
                .accessibilityText(`${this.defaultBehaviorLabel()} prompt (long press for options)`)
                .bindMenu(this.showSendBehaviorMenu, this.renderSendBehaviorMenu(), {
                  aboutToDisappear: () => {
                    this.showSendBehaviorMenu = false;
                  },
                  onDisappear: () => {
                    this.showSendBehaviorMenu = false;
                  }
                })
                .onClick(() => {
                  if (this.showSendBehaviorMenu) {
                    return;
                  }
                  this.dispatchWithBehavior(this.store.activeTurnSendBehavior);
                })
                .gesture(
                  LongPressGesture({ repeat: false, duration: OrbitTokens.LONG_PRESS_DURATION_MS }).onAction(() => {
                    this.store.triggerHapticPreset('action');
                    this.showSendBehaviorMenu = true;
                  })
                )
              }
            } else {
              Button({ type: ButtonType.Circle, stateEffect: true }) {
                Row()
                  .width(10)
                  .height(10)
                  .borderRadius(2.5)
                  .backgroundColor(this.store.palette.statusDanger)
              }
              .width(OrbitTokens.CONTROL_PILL_MD)
              .height(OrbitTokens.CONTROL_PILL_MD)
              .responseRegion({ x: -4, y: -4, width: 40, height: 40 })
              .padding(0)
              .backgroundColor(this.store.palette.subtleSurface)
              .accessibilityText($r('app.string.a11y_stop_agent'))
              .onClick(() => {
                this.store.interruptCurrentAgent();
              })
            }
          } else if (this.canSend()) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_arrow_up'),
                iconSize: 14,
                iconColor: this.store.palette.onAccent
              })
            }
            .width(OrbitTokens.CONTROL_PILL_MD)
            .height(OrbitTokens.CONTROL_PILL_MD)
            .responseRegion({ x: -4, y: -4, width: 40, height: 40 })
            .padding(0)
            .backgroundColor(this.store.palette.accentPrimaryFill)
            .accessibilityText($r('app.string.action_send'))
            .onClick(() => {
              this.dispatchWithBehavior(this.store.activeTurnSendBehavior);
            })
          } else {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_mic'),
                iconSize: 14,
                iconColor: this.store.palette.iconPrimary
              })
            }
            .width(OrbitTokens.CONTROL_PILL_MD)
            .height(OrbitTokens.CONTROL_PILL_MD)
            .responseRegion({ x: -4, y: -4, width: 40, height: 40 })
            .padding(0)
            .backgroundColor(this.store.palette.subtleSurface)
            .accessibilityText($r('app.string.composer_voice_start'))
            .onClick(() => {
              dismissHarmonyKeyboard(this.getUIContext());
              this.store.startVoiceDictation(this.getUIContext().getHostContext());
            })
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .padding({ top: OrbitTokens.SPACE_SM })
      .borderRadius(OrbitTokens.RADIUS_XL)
      .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(Color.Transparent)
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: OrbitTokens.SPACE_SM,
      bottom: this.store.keyboardHeightVp > 0
        ? OrbitTokens.SPACE_SM
        : Math.max(OrbitTokens.SPACE_SM, this.store.safeBottomVp)
    })
  }
}
