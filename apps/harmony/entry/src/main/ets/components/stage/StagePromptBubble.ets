import { LengthMetrics } from '@kit.ArkUI';
import { PromptBadgeDto } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitIcon } from '../common/OrbitCommonControls';
import {
  OrbitPromptImageEntry,
  getCachedPromptImage,
  invalidatePromptImageCacheEntry,
  loadPromptImage,
  lookupRecentSentTurnImage
} from './OrbitPromptImageCache';
import {
  RelativeTimestampParts,
  formatRelativeTimestampParts
} from './StageFoldLogic';
import {
  SeparatedPromptBadges,
  separatePromptBadges,
  stripDuplicatedLeadingDirective
} from './StagePromptLogic';

export { SeparatedPromptBadges, separatePromptBadges, stripDuplicatedLeadingDirective };

const PROMPT_IMAGE_THUMB_SIZE_VP: number = 56;

@ComponentV2
struct OrbitPromptImageThumbnail {
  @Param @Require badge: PromptBadgeDto;
  @Param allImageBadges: PromptBadgeDto[] = [];
  @Param cleanText: string = '';
  @Param imageIndex: number = 0;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';

  @Local private thumbStatus: 'loading' | 'ready' | 'fallback' = 'loading';
  @Local private imageUri: string = '';
  @Local private resolvedPath: string = '';
  @Local private isLocalSeed: boolean = false;

  private loadSeq: number = 0;
  private disposed: boolean = false;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  aboutToAppear(): void {
    this.disposed = false;
    this.resolveAndLoad(false);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.loadSeq += 1;
  }

  @Monitor('badge', 'hostId', 'agentId', 'cwd', 'imageIndex', 'cleanText')
  onTargetChanged(_mon: IMonitor): void {
    this.resolveAndLoad(false);
  }

  private resolveEffectiveHostId(): string {
    const clean = this.hostId.trim();
    return clean.length > 0 ? clean : this.store.selectedHostId.trim();
  }

  private resolveEffectiveCwd(): string {
    const clean = this.cwd.trim();
    if (clean.length > 0) {
      return clean;
    }
    return this.store.activeCwd.trim().length > 0 ? this.store.activeCwd.trim() : '~';
  }

  private resolveAndLoad(skipLocalSeed: boolean): void {
    this.loadSeq += 1;
    const seq = this.loadSeq;
    const effHost = this.resolveEffectiveHostId();
    const effCwd = this.resolveEffectiveCwd();
    const effAgent = this.agentId.trim().length > 0 ? this.agentId.trim() : null;
    const rawBadgePath = this.badge.path !== undefined && this.badge.path !== null
      ? this.badge.path.trim()
      : '';
    const recent = rawBadgePath.length === 0
      ? lookupRecentSentTurnImage(effHost, effAgent, this.cleanText, this.imageIndex, this.badge.label)
      : null;
    const effPath = rawBadgePath.length > 0
      ? rawBadgePath
      : (recent !== null && recent.path !== null ? recent.path.trim() : '');

    if (effPath.length > 0 && effHost.length > 0) {
      const cached = getCachedPromptImage(effHost, effPath);
      if (cached !== null) {
        if (cached.status === 'ready' && (!skipLocalSeed || !cached.isLocalSeed)) {
          this.thumbStatus = 'ready';
          this.imageUri = cached.uri;
          this.resolvedPath = cached.resolvedPath;
          this.isLocalSeed = cached.isLocalSeed;
          return;
        }
        if (cached.status === 'error') {
          if (!skipLocalSeed && recent !== null && recent.localUri !== null && recent.localUri.length > 0) {
            this.thumbStatus = 'ready';
            this.imageUri = recent.localUri;
            this.resolvedPath = effPath;
            this.isLocalSeed = true;
            return;
          }
          this.thumbStatus = 'fallback';
          this.imageUri = '';
          this.resolvedPath = effPath;
          this.isLocalSeed = false;
          return;
        }
      }
      if (!skipLocalSeed && recent !== null && recent.localUri !== null && recent.localUri.length > 0) {
        this.thumbStatus = 'ready';
        this.imageUri = recent.localUri;
        this.resolvedPath = effPath;
        this.isLocalSeed = true;
        return;
      }
      this.thumbStatus = 'loading';
      this.imageUri = '';
      this.resolvedPath = effPath;
      this.isLocalSeed = false;
      void loadPromptImage(effHost, effCwd, effPath).then((entry: OrbitPromptImageEntry) => {
        if (this.disposed || seq !== this.loadSeq) {
          return;
        }
        if (entry.status === 'ready' && entry.uri.length > 0) {
          this.thumbStatus = 'ready';
          this.imageUri = entry.uri;
          this.resolvedPath = entry.resolvedPath;
          this.isLocalSeed = entry.isLocalSeed;
        } else {
          this.thumbStatus = 'fallback';
          this.imageUri = '';
          this.isLocalSeed = false;
        }
      });
      return;
    }

    if (!skipLocalSeed && recent !== null && recent.localUri !== null && recent.localUri.length > 0) {
      this.thumbStatus = 'ready';
      this.imageUri = recent.localUri;
      this.resolvedPath = '';
      this.isLocalSeed = true;
      return;
    }

    this.thumbStatus = 'fallback';
    this.imageUri = '';
    this.resolvedPath = '';
    this.isLocalSeed = false;
  }

  private openGalleryLightbox(): void {
    if (this.imageUri.length === 0) {
      return;
    }
    const effHost = this.resolveEffectiveHostId();
    const effAgent = this.agentId.trim().length > 0 ? this.agentId.trim() : null;
    const uris: string[] = [];
    const labels: string[] = [];
    let targetIdx = 0;

    for (let i = 0; i < this.allImageBadges.length; i++) {
      const sibling = this.allImageBadges[i];
      if (i === this.imageIndex) {
        targetIdx = uris.length;
        uris.push(this.imageUri);
        labels.push(this.badge.label);
        continue;
      }
      const sibRawPath = sibling.path !== undefined && sibling.path !== null ? sibling.path.trim() : '';
      const sibRecent = sibRawPath.length === 0
        ? lookupRecentSentTurnImage(effHost, effAgent, this.cleanText, i, sibling.label)
        : null;
      const sibPath = sibRawPath.length > 0
        ? sibRawPath
        : (sibRecent !== null && sibRecent.path !== null ? sibRecent.path.trim() : '');
      const cachedSib = sibPath.length > 0 && effHost.length > 0
        ? getCachedPromptImage(effHost, sibPath)
        : null;
      const sibUri = cachedSib !== null && cachedSib.status === 'ready'
        ? cachedSib.uri
        : (sibRecent !== null && sibRecent.localUri !== null ? sibRecent.localUri : '');
      if (sibUri.length > 0) {
        uris.push(sibUri);
        labels.push(sibling.label);
      }
    }

    if (uris.length > 1) {
      this.store.openImageGalleryModal(uris, labels, targetIdx);
    } else {
      this.store.openImageViewerModal(this.imageUri, this.badge.label);
    }
  }

  build() {
    if (this.thumbStatus === 'loading') {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_image'),
          iconSize: 18,
          iconColor: ORBIT_COLOR.fgFaint
        })
      }
      .width(PROMPT_IMAGE_THUMB_SIZE_VP)
      .height(PROMPT_IMAGE_THUMB_SIZE_VP)
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .accessibilityText(this.badge.label)
    } else if (this.thumbStatus === 'ready' && this.imageUri.length > 0) {
      Stack({ alignContent: Alignment.Center }) {
        Image(this.imageUri)
          .width(PROMPT_IMAGE_THUMB_SIZE_VP)
          .height(PROMPT_IMAGE_THUMB_SIZE_VP)
          .objectFit(ImageFit.Cover)
          .draggable(false)
          .onError(() => {
            const effHost = this.resolveEffectiveHostId();
            if (this.isLocalSeed && this.resolvedPath.length > 0 && effHost.length > 0) {
              invalidatePromptImageCacheEntry(effHost, this.resolvedPath);
              this.resolveAndLoad(true);
              return;
            }
            this.thumbStatus = 'fallback';
            this.imageUri = '';
          })
      }
      .width(PROMPT_IMAGE_THUMB_SIZE_VP)
      .height(PROMPT_IMAGE_THUMB_SIZE_VP)
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .clip(true)
      .accessibilityText($r('app.string.stage_preview_image', this.badge.label))
      .onClick(() => {
        this.openGalleryLightbox();
      })
    } else {
      Row({ space: 4 }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_file_image'),
          iconSize: 12,
          iconColor: ORBIT_COLOR.iconSecondary
        })
        Text(this.badge.label)
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 160 })
      }
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .alignItems(VerticalAlign.Center)
    }
  }
}

/**
 * Shared Desktop-aligned prompt bubble used by `StagePromptRow`, `StageTurnView`,
 * `StageAgentMessageCard` (`direct_prompt_bubble`), and `OrbitScopedAgentTabs`:
 * - Right-aligned `56×56vp` rounded-12 image thumbnails cleanly ABOVE the bubble (with tap-to-Lightbox gallery).
 * - Non-image context & attachment badges rendered INSIDE the top of the bubble (with clickable files).
 * - Elevated `.prompt-bubble-surface` styling (`userBubble` + hairline border + subtle shadow).
 * - Optional quiet right-aligned action row below (`timestamp` + `Copy` + `Undo / Rewind`).
 */
@ComponentV2
export struct StagePromptBubble {
  @Param displayText: string = '';
  @Param slashDirective: string = '';
  @Param badges: PromptBadgeDto[] = [];
  @Param inferredBadges: PromptBadgeDto[] = [];
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param promptSeq: number = 0;
  @Param timestampMs: number = 0;
  @Param showActions: boolean = false;
  @Param canRewind: boolean = false;
  @Param sourceLabel: string = '';
  @Param canNavigateSource: boolean = false;
  @Param onTapSource: () => void = () => {};

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private promptExpanded: boolean = false;

  @Monitor('displayText')
  onPromptDisplayChanged(_mon: IMonitor): void {
    this.promptExpanded = false;
  }

  @Computed
  get isLongPrompt(): boolean {
    const body = this.trimmedBody;
    if (body.length > 220) {
      return true;
    }
    let newlines = 0;
    for (let i = 0; i < body.length; i++) {
      if (body.charCodeAt(i) === 10) {
        newlines += 1;
        if (newlines >= 4) {
          return true;
        }
      }
    }
    return false;
  }

  @Computed
  get separated(): SeparatedPromptBadges {
    const effectiveBadges = this.badges.length > 0 ? this.badges : this.inferredBadges;
    return separatePromptBadges(this.slashDirective, effectiveBadges);
  }

  @Computed
  get trimmedBody(): string {
    return stripDuplicatedLeadingDirective(this.displayText, this.separated.slashDirective);
  }

  @Computed
  get hasBubbleContent(): boolean {
    return (
      this.separated.attachmentBadges.length > 0 ||
      this.separated.slashDirective.length > 0 ||
      this.trimmedBody.length > 0
    );
  }

  @Computed
  get hasAnyVisibleContent(): boolean {
    return this.hasBubbleContent || this.separated.imageBadges.length > 0;
  }

  @Computed
  get copyPayload(): string {
    if (this.trimmedBody.length > 0) {
      if (this.separated.slashDirective.length > 0) {
        return `${this.separated.slashDirective} ${this.trimmedBody}`;
      }
      return this.trimmedBody;
    }
    if (this.separated.slashDirective.length > 0) {
      return this.separated.slashDirective;
    }
    const allBadges = this.badges.length > 0 ? this.badges : this.inferredBadges;
    const labels: string[] = [];
    for (let i = 0; i < allBadges.length; i++) {
      if (allBadges[i].label.trim().length > 0) {
        labels.push(allBadges[i].label.trim());
      }
    }
    return labels.join(' ');
  }

  @Computed
  get promptTimestamp(): RelativeTimestampParts {
    if (!this.showActions || this.timestampMs <= 0) {
      return { kind: 'none', value: 0, dateText: '' };
    }
    const approxAgeSec = Math.floor((Date.now() - this.timestampMs) / 1000);
    if (approxAgeSec >= 7 * 86400) {
      return formatRelativeTimestampParts(this.timestampMs, Math.floor(Date.now() / 1000));
    }
    const nowSec = Math.max(Math.floor(Date.now() / 1000), this.store.liveClockMin * 60);
    return formatRelativeTimestampParts(this.timestampMs, nowSec);
  }

  private badgeDisplaySymbol(kind: string, label: string): Resource {
    if (kind === 'image') {
      return $r('app.media.ic_lucide_file_image');
    }
    if (kind === 'skill') {
      return $r('app.media.ic_lucide_sparkles');
    }
    if (kind === 'command' || kind === 'terminal') {
      return $r('app.media.ic_lucide_square_terminal');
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
    if (kind === 'staged') {
      return $r('app.media.ic_lucide_git_compare_arrows');
    }
    if (kind === 'diff' || kind === 'git_diff') {
      return label.toLowerCase().includes('staged')
        ? $r('app.media.ic_lucide_git_compare_arrows')
        : $r('app.media.ic_lucide_file_diff');
    }
    if (kind === 'pdf') {
      return $r('app.media.ic_lucide_file_text');
    }
    if (kind === 'video') {
      return $r('app.media.ic_lucide_film');
    }
    if (kind === 'audio') {
      return $r('app.media.ic_lucide_music');
    }
    if (kind === 'quote') {
      return $r('app.media.ic_lucide_quote');
    }
    return resolveSemanticFileSymbol(label.startsWith('@') ? label.substring(1) : label);
  }

  private isMonoAttachmentKind(kind: string): boolean {
    return (
      kind === 'file' ||
      kind === 'quote' ||
      kind === 'skill' ||
      kind === 'command' ||
      kind === 'folder' ||
      kind === 'pr' ||
      kind === 'web' ||
      kind === 'pdf' ||
      kind === 'audio' ||
      kind === 'video'
    );
  }

  private isClickableFileBadge(badge: PromptBadgeDto): boolean {
    if (badge.kind !== 'file' && badge.kind !== 'quote') {
      return false;
    }
    const target = badge.path !== undefined && badge.path !== null && badge.path.trim().length > 0
      ? badge.path.trim()
      : badge.label.trim();
    return target.length > 0;
  }

  private openAttachmentBadge(badge: PromptBadgeDto): void {
    const target = badge.path !== undefined && badge.path !== null && badge.path.trim().length > 0
      ? badge.path.trim()
      : badge.label.trim();
    if (target.length === 0) {
      return;
    }
    const cleanTarget = target.startsWith('@') ? target.substring(1) : target;
    const effHost = this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
    const effCwd = this.cwd.trim().length > 0 ? this.cwd.trim() : this.store.activeCwd.trim();
    if (effHost.length > 0) {
      this.store.openSidePanelFileTab(effHost, effCwd.length > 0 ? effCwd : '~', cleanTarget);
      this.store.triggerHapticPreset('selection');
    }
  }

  private confirmRewindToPrompt(): void {
    if (this.promptSeq <= 0) {
      return;
    }
    const seq = this.promptSeq;
    this.getUIContext().showAlertDialog({
      title: $r('app.string.stage_rewind_title'),
      message: $r('app.string.stage_rewind_message'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      buttons: [
        {
          value: $r('app.string.action_cancel'),
          fontColor: this.store.palette.fgSecondary,
          action: () => {}
        },
        {
          value: $r('app.string.stage_rewind_messages_only'),
          fontColor: this.store.palette.fgPrimary,
          action: () => {
            void this.store.rewindAgent(seq, false);
          }
        },
        {
          value: $r('app.string.stage_rewind_restore_files'),
          fontColor: this.store.palette.statusDanger,
          action: () => {
            void this.store.rewindAgent(seq, true);
          }
        }
      ]
    });
  }

  private sourceProvenanceIcon(): Resource {
    const lower = this.sourceLabel.trim().toLowerCase();
    if (lower.includes('personal') || lower.includes('个人代理') || lower.includes('router')) {
      return $r('app.media.ic_lucide_bot');
    }
    return $r('app.media.ic_lucide_message_square_text');
  }

  @Builder
  private renderPromptTimestamp() {
    if (this.promptTimestamp.kind === 'just_now') {
      Text($r('app.string.time_justNow'))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    } else if (this.promptTimestamp.kind === 'mins') {
      Text($r('app.string.stage_time_mins_ago', this.promptTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    } else if (this.promptTimestamp.kind === 'hours') {
      Text($r('app.string.stage_time_hours_ago', this.promptTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    } else if (this.promptTimestamp.kind === 'days') {
      Text($r('app.string.stage_time_days_ago', this.promptTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    } else if (this.promptTimestamp.kind === 'date' && this.promptTimestamp.dateText.length > 0) {
      Text(this.promptTimestamp.dateText)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    }
  }

  build() {
    if (this.hasAnyVisibleContent) {
      Column({ space: 0 }) {
        if (this.sourceLabel.trim().length > 0) {
          Row({ space: 4 }) {
            OrbitIcon({
              icon: this.sourceProvenanceIcon(),
              iconSize: 11,
              iconColor: ORBIT_COLOR.fgMuted
            })
            Text($r('app.string.stage_from_source', this.sourceLabel.trim()))
              .fontSize(OrbitTokens.FONT_META)
              .fontWeight(FontWeight.Medium)
              .fontColor(ORBIT_COLOR.fgMuted)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .padding({ right: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_XS })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            if (this.canNavigateSource) {
              this.onTapSource();
            }
          })
        }

        // Right-aligned 56x56vp rounded-12 image thumbnails cleanly ABOVE the bubble (Desktop parity)
        if (this.separated.imageBadges.length > 0) {
          Flex({
            wrap: FlexWrap.Wrap,
            justifyContent: FlexAlign.End,
            space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) }
          }) {
            ForEach(
              this.separated.imageBadges,
              (badge: PromptBadgeDto, idx: number) => {
                OrbitPromptImageThumbnail({
                  badge: badge,
                  allImageBadges: this.separated.imageBadges,
                  cleanText: this.trimmedBody,
                  imageIndex: idx,
                  hostId: this.hostId,
                  agentId: this.agentId,
                  cwd: this.cwd
                })
              },
              (badge: PromptBadgeDto, idx: number): string =>
                `uimg_${badge.path ?? badge.label}_${idx}`
            )
          }
          .constraintSize({ maxWidth: '86%' })
          .margin({ bottom: this.hasBubbleContent ? 6 : 0 })
        }

        if (this.hasBubbleContent) {
          Column({ space: 6 }) {
            // Non-image context & attachment badges inside the top of the bubble (Desktop parity)
            if (this.separated.attachmentBadges.length > 0) {
              Flex({
                wrap: FlexWrap.Wrap,
                space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) }
              }) {
                ForEach(
                  this.separated.attachmentBadges,
                  (badge: PromptBadgeDto, idx: number) => {
                    Row({ space: 5 }) {
                      OrbitIcon({
                        icon: this.badgeDisplaySymbol(badge.kind, badge.label),
                        iconSize: 12,
                        iconColor: ORBIT_COLOR.iconSecondary
                      })
                      Text(badge.label)
                        .attributeModifier(
                          this.isMonoAttachmentKind(badge.kind)
                            ? orbitTextMono(ORBIT_COLOR.fgSecondary, FontWeight.Medium)
                            : orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium)
                        )
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ maxWidth: 200 })
                    }
                    .padding({
                      left: OrbitTokens.SPACE_SM,
                      right: OrbitTokens.SPACE_SM,
                      top: 3,
                      bottom: 3
                    })
                    .backgroundColor(ORBIT_COLOR.recessed)
                    .borderRadius(OrbitTokens.RADIUS_SM)
                    .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                    .alignItems(VerticalAlign.Center)
                    .onClick(() => {
                      if (this.isClickableFileBadge(badge)) {
                        this.openAttachmentBadge(badge);
                      }
                    })
                  },
                  (badge: PromptBadgeDto, idx: number): string => `pb_${badge.kind}_${badge.label}_${idx}`
                )
              }
              .width('100%')
            }

            if (this.separated.slashDirective.length > 0) {
              Text(this.separated.slashDirective)
                .attributeModifier(orbitTextMono(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_MICRO,
                  bottom: OrbitTokens.SPACE_MICRO
                })
                .backgroundColor(ORBIT_COLOR.accentPrimarySoft)
                .borderRadius(999)
            }

            if (this.trimmedBody.length > 0) {
              Text(this.trimmedBody)
                .attributeModifier(orbitTextBody(ORBIT_COLOR.fgPrimary))
                .lineHeight(OrbitTokens.LINE_HEIGHT_BUBBLE)
                .letterSpacing(0.1)
                .wordBreak(WordBreak.BREAK_WORD)
                .copyOption(CopyOptions.LocalDevice)
                .textAlign(TextAlign.Start)
                .maxLines(this.isLongPrompt && !this.promptExpanded ? 5 : 999)
                .textOverflow({ overflow: TextOverflow.Ellipsis })

              if (this.isLongPrompt) {
                Text(
                  this.promptExpanded
                    ? $r('app.string.stage_show_less')
                    : $r('app.string.stage_show_more')
                )
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                  .padding({ top: OrbitTokens.SPACE_MICRO })
              }
            }
          }
          .padding({
            left: 14,
            right: 14,
            top: 10,
            bottom: 10
          })
          .borderRadius(OrbitTokens.RADIUS_XL)
          .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
          .constraintSize({ maxWidth: '86%' })
          .alignItems(HorizontalAlign.Start)
          .clip(true)
          .onClick(() => {
            if (this.isLongPrompt) {
              OrbitTheme.animateDisclosure(
                this.getUIContext(),
                this.store.shellStore.reducedMotion,
                () => {
                  this.promptExpanded = !this.promptExpanded;
                }
              );
              this.store.triggerHapticPreset('selection');
              return;
            }
            if (this.canNavigateSource) {
              this.onTapSource();
            }
          })
        }

        // Quiet right-aligned user prompt action bar below bubble (timestamp + Copy + Undo)
        if (this.showActions && (this.promptTimestamp.kind !== 'none' || this.copyPayload.length > 0 || (this.canRewind && this.promptSeq > 0))) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            if (this.promptTimestamp.kind !== 'none') {
              this.renderPromptTimestamp()
            }

            if (this.copyPayload.length > 0) {
              OrbitCopyIconButton({
                content: this.copyPayload,
                toastLabel: 'Copied prompt',
                accessibilityLabel: $r('app.string.action_copy'),
                buttonSize: 22,
                iconSize: 13,
                iconColor: ORBIT_COLOR.fgMuted
              })
                .responseRegion({ x: -8, y: -8, width: 38, height: 38 })
            }

            if (this.canRewind && this.promptSeq > 0) {
              Button({ type: ButtonType.Circle, stateEffect: true }) {
                OrbitIcon({
                  icon: $r('app.media.ic_lucide_undo_2'),
                  iconSize: 13,
                  iconColor: ORBIT_COLOR.fgMuted
                })
              }
              .width(22)
              .height(22)
              .responseRegion({ x: -8, y: -8, width: 38, height: 38 })
              .padding(0)
              .backgroundColor(Color.Transparent)
              .accessibilityText($r('app.string.stage_undo_to_here'))
              .onClick(() => {
                this.store.triggerHapticPreset('selection');
                this.confirmRewindToPrompt();
              })
            }
          }
          .padding({ top: 4, right: OrbitTokens.SPACE_SM })
          .constraintSize({ minHeight: 24 })
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.End)
    }
  }
}
