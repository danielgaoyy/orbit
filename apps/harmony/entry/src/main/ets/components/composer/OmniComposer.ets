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
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { orbitLogWarn } from '../../model/OrbitLogger';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitTokens,
  orbitButtonMeta,
  orbitCompactMenu,
  orbitComposerArea,
  orbitMenuHeaderItem,
  orbitMenuItem,
  orbitMenuSymbol,
  orbitSurface,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead,
  orbitTintColorFilter,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitMenuSectionHeader, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';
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
import { ContextOccupancyPill } from './ContextOccupancyPill';
import { ModelPickerSheet, OrbitProviderBrandIcon } from './ModelPickerSheet';

const MENTION_RANK_DEBOUNCE_MS: number = 80;

@ComponentV2
export struct OmniComposer {
  @Local dismissedTriggerToken: string = '';
  @Local planShelfExpanded: boolean = false;
  @Local caretOffset: number = 0;
  @Local debouncedMentionCandidates: MentionCandidateDto[] = [];
  @Local showSendBehaviorMenu: boolean = false;
  @Local showAttachmentPopover: boolean = false;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  private mentionDebounceTimerId: number = -1;
  private mentionDebounceSeq: number = 0;
  private lastMentionQueryKey: string = '';
  private mentionCandidatesQueryKey: string = '';
  private caretState: ComposerCaretState = createInitialComposerCaretState();

  aboutToDisappear(): void {
    this.clearMentionDebounceTimer();
    this.store.flushComposerDraftNow();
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
    if (slug === 'auto' || slug === 'accept_edits') {
      return $r('app.media.ic_shield_check');
    }
    if (slug === 'full_access') {
      return $r('app.media.ic_shield_off');
    }
    return $r('app.media.ic_shield');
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

  private queuedPromptIndexById(itemId: string): number {
    const list = this.store.activeQueuedPrompts;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === itemId) {
        return i;
      }
    }
    return -1;
  }

  private canMoveQueuedUp(itemId: string): boolean {
    return !this.store.isActiveQueueItemBusy(itemId) && this.queuedPromptIndexById(itemId) > 0;
  }

  private canMoveQueuedDown(itemId: string): boolean {
    if (this.store.isActiveQueueItemBusy(itemId)) {
      return false;
    }
    const idx = this.queuedPromptIndexById(itemId);
    return idx >= 0 && idx < this.store.activeQueuedPrompts.length - 1;
  }

  private async pickPhotos(): Promise<void> {
    try {
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = 4;
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const result = await photoPicker.select(opts);
      const uris: string[] = result.photoUris;
      for (let i = 0; i < uris.length; i++) {
        await this.store.attachPhotoUri(uris[i]);
      }
    } catch (e) {
      orbitLogWarn('OrbitComposer', 'PhotoViewPicker error', e as Object);
    }
  }

  private async launchCamera(): Promise<void> {
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.Context;
      const profile: cameraPicker.PickerProfile = {
        cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK
      };
      const result = await cameraPicker.pick(hostCtx, [cameraPicker.PickerMediaType.PHOTO], profile);
      if (result.resultCode === 0 && result.resultUri.length > 0) {
        await this.store.attachPhotoUri(result.resultUri);
      }
    } catch (e) {
      orbitLogWarn('OrbitComposer', 'cameraPicker error', e as Object);
    }
  }

  private async pickFiles(): Promise<void> {
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.Context;
      const docOpts = new picker.DocumentSelectOptions();
      docOpts.maxSelectNumber = 4;
      const docPicker = new picker.DocumentViewPicker(hostCtx);
      const uris: string[] = await docPicker.select(docOpts);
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
    if (candidate.kind === 'git_diff' || candidate.kind === 'staged') {
      return $r('sys.symbol.arrow_left_arrow_right');
    }
    if (candidate.kind === 'terminal') {
      return $r('sys.symbol.code');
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
      return $r('sys.symbol.picture');
    }
    if (kind === 'diff' || kind === 'staged' || kind === 'git_diff') {
      return $r('sys.symbol.arrow_left_arrow_right');
    }
    if (kind === 'terminal') {
      return $r('sys.symbol.code');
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
        Row({ space: OrbitTokens.SPACE_SM }) {
          SymbolGlyph($r('sys.symbol.picture'))
            .fontSize(16)
            .fontColor([this.store.palette.iconPrimary])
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
          SymbolGlyph($r('sys.symbol.camera'))
            .fontSize(15)
            .fontColor([this.store.palette.iconPrimary])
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
          SymbolGlyph($r('sys.symbol.paperclip'))
            .fontSize(15)
            .fontColor([this.store.palette.iconPrimary])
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
              ? 'Waiting for Approval (Queue Only)'
              : 'Active Turn Delivery',
            true
          );
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        if (!this.store.isActiveAgentAwaitingPermission()) {
          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_right'), this.store.palette.accentPrimary),
            content: 'Steer',
            labelInfo: 'Guide active turn'
          })
            .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
            .onClick(() => {
              this.dispatchWithBehavior('steer');
            })

          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.bolt'), this.store.palette.statusWarning),
            content: 'Interrupt & Send',
            labelInfo: 'Stop current turn first'
          })
            .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
            .onClick(() => {
              this.dispatchWithBehavior('interrupt');
            })
        }

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_up_to_line'), this.store.palette.iconPrimary),
          content: 'Queue',
          labelInfo: 'Run after current turn'
        })
          .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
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
          this.renderMenuHeader('Access Permissions', true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.security_shield'), this.store.palette.iconPrimary),
          content: 'Always Ask',
          labelInfo: 'Ask before edits',
          symbolEndIcon: normalizeModeSlug(this.store.composerMode) === 'default'
            ? orbitMenuSymbol(
              $r('sys.symbol.checkmark'),
              this.store.palette.accentPrimary,
              OrbitTokens.MENU_END_ICON_SIZE
            )
            : undefined
        })
          .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
          .onClick(() => {
            this.store.setSessionMode('default');
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.checkmark_shield'), this.store.palette.accentPrimary),
          content: 'Auto',
          labelInfo: 'Guardian policy',
          symbolEndIcon: normalizeModeSlug(this.store.composerMode) === 'auto'
            ? orbitMenuSymbol(
              $r('sys.symbol.checkmark'),
              this.store.palette.accentPrimary,
              OrbitTokens.MENU_END_ICON_SIZE
            )
            : undefined
        })
          .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
          .onClick(() => {
            this.store.setSessionMode('auto');
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.checkmark_shield'), this.store.palette.iconPrimary),
          content: 'Accept Edits',
          labelInfo: 'Auto-approve edits',
          symbolEndIcon: normalizeModeSlug(this.store.composerMode) === 'accept_edits'
            ? orbitMenuSymbol(
              $r('sys.symbol.checkmark'),
              this.store.palette.accentPrimary,
              OrbitTokens.MENU_END_ICON_SIZE
            )
            : undefined
        })
          .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
          .onClick(() => {
            this.store.setSessionMode('accept_edits');
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.shield_checkered'), this.store.palette.statusWarning),
          content: 'Full Access',
          labelInfo: 'No prompts',
          symbolEndIcon: normalizeModeSlug(this.store.composerMode) === 'full_access'
            ? orbitMenuSymbol(
              $r('sys.symbol.checkmark'),
              this.store.palette.accentPrimary,
              OrbitTokens.MENU_END_ICON_SIZE
            )
            : undefined
        })
          .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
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
                      SymbolGlyph(slashCommandSymbol(cmd.id))
                        .fontSize(16)
                        .fontColor([this.store.palette.iconSecondary])
                      Text(cmd.command)
                        .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
                      Text(cmd.description)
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
                      SymbolGlyph(this.candidateSymbol(cand))
                        .fontSize(16)
                        .fontColor([this.store.palette.iconSecondary])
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
  private renderQueueSwipeDelete(itemId: string) {
    Button('Delete', { type: ButtonType.Normal, stateEffect: true })
      .attributeModifier(
        orbitButtonMeta(this.store.palette.onAccent, this.store.palette.statusDanger)
      )
      .height('100%')
      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
      .enabled(!this.store.isActiveQueueItemBusy(itemId))
      .onClick(() => {
        if (!this.store.isActiveQueueItemBusy(itemId)) {
          void this.store.removeQueuedPrompt(itemId);
        }
      })
  }

  @Builder
  private renderQueuedPromptsTray() {
    if (this.store.activeQueuedPrompts.length > 0) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row() {
          Text(`Queued (${this.store.activeQueuedPrompts.length})`)
            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
          Blank()
          Text($r('app.string.composer_queue_hint'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })

        List({ space: OrbitTokens.SPACE_XS }) {
          ForEach(
            this.store.activeQueuedPrompts,
            (qItem: QueuedPromptItem) => {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  if (this.store.activeQueuedPrompts.length > 1) {
                    Column({ space: 2 }) {
                      Button({ type: ButtonType.Normal, stateEffect: true }) {
                        SymbolGlyph($r('sys.symbol.chevron_up'))
                          .fontSize(10)
                          .fontColor([
                            this.canMoveQueuedUp(qItem.id)
                              ? this.store.palette.iconSecondary
                              : this.store.palette.fgFaint
                          ])
                      }
                      .width(22)
                      .height(16)
                      .padding(0)
                      .backgroundColor(Color.Transparent)
                      .enabled(this.canMoveQueuedUp(qItem.id))
                      .accessibilityText($r('app.string.a11y_move_queued_prompt_up'))
                      .onClick(() => {
                        this.store.moveQueuedPrompt(qItem.id, -1);
                      })

                      Button({ type: ButtonType.Normal, stateEffect: true }) {
                        SymbolGlyph($r('sys.symbol.chevron_down'))
                          .fontSize(10)
                          .fontColor([
                            this.canMoveQueuedDown(qItem.id)
                              ? this.store.palette.iconSecondary
                              : this.store.palette.fgFaint
                          ])
                      }
                      .width(22)
                      .height(16)
                      .padding(0)
                      .backgroundColor(Color.Transparent)
                      .enabled(this.canMoveQueuedDown(qItem.id))
                      .accessibilityText($r('app.string.a11y_move_queued_prompt_down'))
                      .onClick(() => {
                        this.store.moveQueuedPrompt(qItem.id, 1);
                      })
                    }
                  }

                  Text(
                    qItem.displayPrompt.length > 0
                      ? qItem.displayPrompt
                      : qItem.badges.map((b: PromptBadgeDto) => b.label).join(' ')
                  )
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                    .enabled(!this.store.isActiveQueueItemBusy(qItem.id))
                    .onClick(() => {
                      if (!this.store.isActiveQueueItemBusy(qItem.id)) {
                        void this.store.editQueuedPrompt(qItem.id);
                      }
                    })

                  Row({ space: OrbitTokens.SPACE_XS }) {
                    // Never allow Send/Steer while waiting on a pending permission or question (P0-2),
                    // or on an older v4 daemon that does not advertise `supports_safe_queue_flush` (P0-A).
                    if (this.store.isActiveAgentAwaitingPermission()) {
                      Text($r('app.string.composer_queue_waiting'))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                    } else if (!this.store.canSafelyFlushActiveQueuedPrompt()) {
                      Text($r('app.string.stage_delivery_queued'))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                    } else if (this.store.isActiveAgentRunning()) {
                      Button('Steer', { type: ButtonType.Capsule, stateEffect: true })
                        .attributeModifier(
                          orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                        )
                        .height(OrbitTokens.CONTROL_PILL_MD)
                        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                        .enabled(!this.store.isActiveQueueItemBusy(qItem.id))
                        .onClick(() => {
                          if (!this.store.isActiveQueueItemBusy(qItem.id)) {
                            void this.store.steerQueuedPromptNow(qItem.id);
                          }
                        })
                    } else {
                      Button('Send', { type: ButtonType.Capsule, stateEffect: true })
                        .attributeModifier(
                          orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                        )
                        .height(OrbitTokens.CONTROL_PILL_MD)
                        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                        .enabled(!this.store.isActiveQueueItemBusy(qItem.id))
                        .onClick(() => {
                          if (!this.store.isActiveQueueItemBusy(qItem.id)) {
                            void this.store.sendQueuedPromptNow(qItem.id);
                          }
                        })
                    }

                    Button({ type: ButtonType.Circle, stateEffect: true }) {
                      SymbolGlyph($r('sys.symbol.xmark'))
                        .fontSize(12)
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .fontColor([this.store.palette.iconSecondary])
                    }
                    .width(OrbitTokens.CONTROL_PILL_MD)
                    .height(OrbitTokens.CONTROL_PILL_MD)
                    .padding(0)
                    .backgroundColor(Color.Transparent)
                    .enabled(!this.store.isActiveQueueItemBusy(qItem.id))
                    .accessibilityText($r('app.string.a11y_remove_queued_prompt'))
                    .onClick(() => {
                      if (!this.store.isActiveQueueItemBusy(qItem.id)) {
                        void this.store.removeQueuedPrompt(qItem.id);
                      }
                    })
                  }
                }
                .width('100%')
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_XS,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .backgroundColor(this.store.palette.subtleSurface)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .alignItems(VerticalAlign.Center)
              }
              .swipeAction({
                end: {
                  builder: () => {
                    this.renderQueueSwipeDelete(qItem.id);
                  }
                }
              })
            },
            (qItem: QueuedPromptItem): string => qItem.id
          )
        }
        .width('100%')
        .constraintSize({ maxHeight: 148 })
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .padding(OrbitTokens.SPACE_SM)
      .borderRadius(OrbitTokens.RADIUS_XL)
      .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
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
              LoadingProgress()
                .width(18)
                .height(18)
                .color(this.store.palette.iconSecondary)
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
                    SymbolGlyph($r('sys.symbol.xmark'))
                      .fontSize(10)
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .fontColor([$r('sys.color.font_on_primary')])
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
                  SymbolGlyph(resolveSemanticFileSymbol(att.filename))
                    .fontSize(14)
                    .fontColor([this.store.palette.iconSecondary])
                  Text(att.filename)
                    .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: 140 })
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    SymbolGlyph($r('sys.symbol.xmark'))
                      .fontSize(11)
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .fontColor([this.store.palette.iconSecondary])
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
                SymbolGlyph(this.badgeSymbol(badge.kind, badge.label))
                  .fontSize(14)
                  .fontColor([this.store.palette.iconSecondary])
                Text(badge.label)
                  .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  SymbolGlyph($r('sys.symbol.xmark'))
                    .fontSize(11)
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .fontColor([this.store.palette.iconSecondary])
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
                SymbolGlyph($r('sys.symbol.quote'))
                  .fontSize(13)
                  .fontColor([this.store.palette.iconSecondary])
                Text(snip.lineLabel)
                  .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  SymbolGlyph($r('sys.symbol.xmark'))
                    .fontSize(11)
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .fontColor([this.store.palette.iconSecondary])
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
          top: OrbitTokens.SPACE_SM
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

  private planStepSymbol(status: string): Resource {
    if (status === 'completed') {
      return $r('sys.symbol.checkmark_circle_fill');
    }
    if (status === 'failed') {
      return $r('sys.symbol.xmark_circle');
    }
    if (status === 'in_progress') {
      return $r('sys.symbol.dot_circle');
    }
    return $r('sys.symbol.circle');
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
          SymbolGlyph($r('sys.symbol.list_checkmark'))
            .fontSize(14)
            .fontColor([this.store.palette.iconSecondary])

          Text($r('app.string.composer_plan_progress'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
            .layoutWeight(1)

          Text(`${this.completedPlanCount()}/${this.store.stagePlanSteps.length}`)
            .attributeModifier(orbitTextMono(this.store.palette.fgMuted, FontWeight.Medium))

          SymbolGlyph(
            this.planShelfExpanded ? $r('sys.symbol.chevron_down') : $r('sys.symbol.chevron_up')
          )
            .fontSize(12)
            .fontColor([this.store.palette.fgMuted])
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.getUIContext().animateTo(
            OrbitTheme.resolveMotion(OrbitTheme.MOTION_UI, this.store.shellStore.reducedMotion),
            () => {
              this.planShelfExpanded = !this.planShelfExpanded;
            }
          );
        })

        if (this.planShelfExpanded) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            ForEach(
              this.store.stagePlanSteps,
              (step: SessionPlanStepDto) => {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  SymbolGlyph(this.planStepSymbol(step.status))
                    .fontSize(13)
                    .fontColor([this.planStepColor(step.status)])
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
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .borderRadius(OrbitTokens.RADIUS_LG)
      .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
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
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(13)
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .fontColor([this.store.palette.iconSecondary])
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
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_XS
      })
      .alignItems(VerticalAlign.Center)
    }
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
            Button(this.store.activeSlashDirective, { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
              )
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .height(OrbitTokens.CONTROL_PILL_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .margin({ left: OrbitTokens.SPACE_MD })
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
            .constraintSize({ minHeight: OrbitTokens.CONTROL_SM, maxHeight: 132 })
            .padding({
              left: this.store.activeSlashDirective.length > 0 ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_LG,
              right: OrbitTokens.SPACE_LG,
              top: OrbitTokens.SPACE_MD,
              bottom: OrbitTokens.SPACE_XS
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
        .alignItems(VerticalAlign.Center)

        // Bottom Control Bar
        Row({ space: OrbitTokens.SPACE_MICRO }) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.plus'))
              .fontSize(18)
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .fontColor([
                this.store.selectedHostId.length > 0
                  ? this.store.palette.iconSecondary
                  : this.store.palette.fgMuted
              ])
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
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
              .height(OrbitTokens.HIT_COMPACT)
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
                OrbitProviderBrandIcon({ provider: this.store.composerProvider, iconSize: 16 })
                Text(this.store.currentModelDisplayLabel())
                  .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Normal))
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
                SymbolGlyph($r('sys.symbol.chevron_down'))
                  .fontSize(11)
                  .fontColor([this.store.palette.fgMuted])
                  .flexShrink(0)
              }
              .width('100%')
              .justifyContent(FlexAlign.Start)
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
            .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_SM })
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
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .layoutWeight(1)
          .clip(true)

          // Context Occupancy Pill (thresholds strictly 70 / 90 + /compact on critical)
          ContextOccupancyPill()

          // Fast Mode Toggle Button (Desktop parity: hidden for Gemini/Antigravity & unsupported models)
          if (this.store.currentModelSupportsFastMode() || this.store.composerFastMode) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.bolt'))
                .fontSize(16)
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .fontColor([
                  this.store.composerFastMode
                    ? this.store.palette.accentPrimary
                    : this.store.palette.iconSecondary
                ])
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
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
            Image(this.permissionModeIcon(this.store.composerMode))
              .width(17)
              .height(17)
              .objectFit(ImageFit.Contain)
              .interpolation(ImageInterpolation.High)
              .draggable(false)
              .colorFilter(orbitTintColorFilter(this.store.palette.tintMutedHex))
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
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
              SymbolGlyph($r('sys.symbol.checkmark'))
                .fontSize(16)
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .fontColor([this.store.palette.onAccent])
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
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
                      SymbolGlyph($r('sys.symbol.stop_circle_fill'))
                        .fontSize(15)
                        .fontColor([this.store.palette.statusDanger])
                      Text($r('app.string.action_stop'))
                        .attributeModifier(orbitTextMeta(this.store.palette.statusDanger, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    }
                  }
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: 8, right: 8 })
                  .backgroundColor(Color.Transparent)
                  .accessibilityText($r('app.string.a11y_stop_agent'))
                  .onClick(() => {
                    this.store.interruptCurrentAgent();
                  })
                }

                Button({ type: ButtonType.Circle, stateEffect: true }) {
                  SymbolGlyph(
                    !this.store.isActiveAgentAwaitingPermission() &&
                      this.store.activeTurnSendBehavior === 'steer'
                      ? $r('sys.symbol.arrow_right')
                      : $r('sys.symbol.arrow_up_to_line')
                  )
                    .fontSize(16)
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .fontColor([this.store.palette.onAccent])
                }
                .width(OrbitTokens.HIT_COMPACT)
                .height(OrbitTokens.HIT_COMPACT)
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
                  .width(12)
                  .height(12)
                  .borderRadius(OrbitTokens.RADIUS_XS)
                  .backgroundColor(this.store.palette.statusDanger)
              }
              .width(OrbitTokens.HIT_COMPACT)
              .height(OrbitTokens.HIT_COMPACT)
              .padding(0)
              .backgroundColor(this.store.palette.subtleSurface)
              .accessibilityText($r('app.string.a11y_stop_agent'))
              .onClick(() => {
                this.store.interruptCurrentAgent();
              })
            }
          } else if (this.canSend()) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.arrow_up'))
                .fontSize(16)
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .fontColor([this.store.palette.onAccent])
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
            .padding(0)
            .backgroundColor(this.store.palette.accentPrimaryFill)
            .accessibilityText($r('app.string.action_send'))
            .onClick(() => {
              this.dispatchWithBehavior(this.store.activeTurnSendBehavior);
            })
          } else {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.mic'))
                .fontSize(17)
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .fontColor([this.store.palette.iconPrimary])
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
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
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .borderRadius(OrbitTokens.RADIUS_XXL)
      .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(Color.Transparent)
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: OrbitTokens.SPACE_XS,
      bottom: this.store.keyboardHeightVp > 0
        ? OrbitTokens.SPACE_SM
        : Math.max(OrbitTokens.SPACE_SM, this.store.safeBottomVp)
    })
  }
}
