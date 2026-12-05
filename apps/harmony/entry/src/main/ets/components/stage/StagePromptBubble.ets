import { LengthMetrics, MeasureOptions } from '@kit.ArkUI';
import { PromptBadgeDto, nonBlankPath, resolveScopedCwd } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitInteractiveRowModifier,
  OrbitSurfaceModifier,
  OrbitTextModifier,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitSurface,
  orbitTextBody,
  orbitTextMeta,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitIcon } from '../common/OrbitCommonControls';
import {
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import {
  OrbitPromptImageEntry,
  getCachedPromptImage,
  invalidatePromptImageCacheEntry,
  loadPromptImage,
  lookupRecentSentTurnImage,
  markPromptImageCacheError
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
const PROMPT_IMAGE_THUMB_DECODE_VP: number = PROMPT_IMAGE_THUMB_SIZE_VP * 2;
const PROMPT_IMAGE_HORIZONTAL_THRESHOLD: number = 5;
const PROMPT_COLLAPSED_MAX_LINES: number = 5;
const PROMPT_EXPANDED_MAX_LINES: number = 2147483647;
const PROMPT_BODY_FADE_VEIL_HEIGHT_VP: number = OrbitTokens.SPACE_SECTION;

// Copy & Undo are 28vp (`CONTROL_PILL_SM`) separated by 12vp (`SPACE_MD`) => 40vp center-to-center.
// Symmetric `[-6, 34]` and `[34, 74]` regions hit 40x40vp with zero horizontal overlap.
const PROMPT_ACTION_HIT_REGION: Rectangle = {
  x: -6,
  y: -6,
  width: OrbitTokens.HIT_COMPACT,
  height: OrbitTokens.HIT_COMPACT
};

const COMPACT_PILL_HIT_REGION: Rectangle = {
  x: 0,
  y: -6,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

const SOURCE_LABEL_HIT_REGION: Rectangle = {
  x: 0,
  y: -8,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

// Cached static surface/text/press modifiers (zero `@Trace store.palette` read, zero per-build alloc).
const USER_BUBBLE_SURFACE_MOD: OrbitSurfaceModifier = orbitSurface(
  ORBIT_COLOR.userBubble,
  ORBIT_COLOR.hairline,
  OrbitTokens.HAIRLINE,
  ShadowStyle.OUTER_DEFAULT_XS
);

const CHIP_MONO_TEXT_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgSecondary,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

const SLASH_MONO_TEXT_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.accentPrimary,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

const CHIP_PRESS_BG_MOD: OrbitInteractiveRowModifier = orbitInteractiveRowBg(
  ORBIT_COLOR.recessed,
  ORBIT_COLOR.headerBtnPressed,
  true
);

const TRANSPARENT_PRESS_BG_MOD: OrbitInteractiveRowModifier = orbitInteractiveRowBg(
  Color.Transparent,
  ORBIT_COLOR.headerBtnPressed,
  true
);

const PROMPT_BODY_FADE_VEIL_COLORS: Array<[ResourceColor, number]> = [
  [$r('app.color.orbit_surface_raised_transparent'), 0.0],
  [$r('app.color.orbit_surface_raised'), 1.0]
];

const THUMB_LOADING_PULSE_EFFECT: PulseSymbolEffect = new PulseSymbolEffect();

class OrbitPromptThumbPressModifier implements AttributeModifier<CommonAttribute> {
  private readonly scaleOnPress: boolean;

  constructor(scaleOnPress: boolean) {
    this.scaleOnPress = scaleOnPress;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    instance.scale({ x: 1, y: 1 });
    instance.opacity(1);
  }

  applyPressedAttribute(instance: CommonAttribute): void {
    if (this.scaleOnPress) {
      instance.scale({ x: 0.96, y: 0.96 });
    }
    instance.opacity(0.86);
  }
}

const THUMB_PRESS_MOTION_MOD: OrbitPromptThumbPressModifier =
  new OrbitPromptThumbPressModifier(true);
const THUMB_PRESS_REDUCED_MOD: OrbitPromptThumbPressModifier =
  new OrbitPromptThumbPressModifier(false);

@ReusableV2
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
  @Local private canRetryLoad: boolean = false;

  private loadSeq: number = 0;
  private disposed: boolean = false;
  private cachePath: string = '';
  private cacheCwd: string = '~';
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  aboutToAppear(): void {
    this.disposed = false;
    this.resolveAndLoad(false);
  }

  aboutToRecycle(): void {
    this.disposed = true;
    this.loadSeq += 1;
  }

  aboutToReuse(): void {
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
    const resolved = resolveScopedCwd(
      this.resolveEffectiveHostId(),
      this.cwd,
      this.store.selectedHostId,
      this.store.activeCwd
    );
    return resolved.length > 0 ? resolved : '~';
  }

  private resolveAndLoad(skipLocalSeed: boolean): void {
    this.loadSeq += 1;
    const seq: number = this.loadSeq;
    const effHost: string = this.resolveEffectiveHostId();
    const effCwd: string = this.resolveEffectiveCwd();
    const effAgent: string | null = this.agentId.trim().length > 0 ? this.agentId.trim() : null;
    const rawBadgePath: string = nonBlankPath(this.badge.path);
    const recent = rawBadgePath.length === 0
      ? lookupRecentSentTurnImage(effHost, effAgent, this.cleanText, this.imageIndex, this.badge.label)
      : null;
    const effPath: string = rawBadgePath.length > 0
      ? rawBadgePath
      : (recent !== null ? nonBlankPath(recent.path) : '');

    this.cachePath = effPath;
    this.cacheCwd = effCwd;
    this.canRetryLoad = effHost.length > 0 && effPath.length > 0;

    if (effPath.length > 0 && effHost.length > 0) {
      const cached = getCachedPromptImage(effHost, effPath, effCwd);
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
      void loadPromptImage(effHost, effCwd, effPath).then((entry: OrbitPromptImageEntry): void => {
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

  private retryLoad(): void {
    const effHost: string = this.resolveEffectiveHostId();
    const keyPath: string = this.cachePath.length > 0 ? this.cachePath : this.resolvedPath;
    if (effHost.length === 0 || keyPath.length === 0) {
      return;
    }
    this.store.triggerHapticPreset('selection');
    invalidatePromptImageCacheEntry(effHost, keyPath, this.cacheCwd);
    if (this.resolvedPath.length > 0 && this.resolvedPath !== keyPath) {
      invalidatePromptImageCacheEntry(effHost, this.resolvedPath, this.cacheCwd);
    }
    this.resolveAndLoad(true);
  }

  private handleDecodeError(): void {
    const effHost: string = this.resolveEffectiveHostId();
    const keyPath: string = this.cachePath.length > 0 ? this.cachePath : this.resolvedPath;
    if (this.isLocalSeed && keyPath.length > 0 && effHost.length > 0) {
      invalidatePromptImageCacheEntry(effHost, keyPath, this.cacheCwd);
      if (this.resolvedPath.length > 0 && this.resolvedPath !== keyPath) {
        invalidatePromptImageCacheEntry(effHost, this.resolvedPath, this.cacheCwd);
      }
      this.resolveAndLoad(true);
      return;
    }
    if (keyPath.length > 0 && effHost.length > 0) {
      markPromptImageCacheError(effHost, keyPath, this.cacheCwd);
      if (this.resolvedPath.length > 0 && this.resolvedPath !== keyPath) {
        markPromptImageCacheError(effHost, this.resolvedPath, this.cacheCwd);
      }
    }
    this.thumbStatus = 'fallback';
    this.imageUri = '';
    this.isLocalSeed = false;
    this.canRetryLoad = keyPath.length > 0 && effHost.length > 0;
  }

  private openGalleryLightbox(): void {
    if (this.imageUri.length === 0) {
      return;
    }
    const effHost: string = this.resolveEffectiveHostId();
    const effCwd: string = this.resolveEffectiveCwd();
    const effAgent: string | null = this.agentId.trim().length > 0 ? this.agentId.trim() : null;
    const uris: string[] = [];
    const labels: string[] = [];
    let targetIdx: number = 0;

    for (let i = 0; i < this.allImageBadges.length; i++) {
      const sibling = this.allImageBadges[i];
      if (i === this.imageIndex) {
        targetIdx = uris.length;
        uris.push(this.imageUri);
        labels.push(this.badge.label);
        continue;
      }
      const sibRawPath: string = nonBlankPath(sibling.path);
      const sibRecent = sibRawPath.length === 0
        ? lookupRecentSentTurnImage(effHost, effAgent, this.cleanText, i, sibling.label)
        : null;
      const sibPath: string = sibRawPath.length > 0
        ? sibRawPath
        : (sibRecent !== null ? nonBlankPath(sibRecent.path) : '');
      const cachedSib = sibPath.length > 0 && effHost.length > 0
        ? getCachedPromptImage(effHost, sibPath, effCwd)
        : null;
      const sibUri: string = cachedSib !== null && cachedSib.status === 'ready'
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
        SymbolGlyph($r('sys.symbol.picture'))
          .fontSize(18)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.fgFaint])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .symbolEffect(THUMB_LOADING_PULSE_EFFECT, !this.shellStore.reducedMotion)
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
          .sourceSize({
            width: PROMPT_IMAGE_THUMB_DECODE_VP,
            height: PROMPT_IMAGE_THUMB_DECODE_VP
          })
          .objectFit(ImageFit.Cover)
          .draggable(false)
          .onError((): void => {
            this.handleDecodeError();
          })
      }
      .width(PROMPT_IMAGE_THUMB_SIZE_VP)
      .height(PROMPT_IMAGE_THUMB_SIZE_VP)
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .clip(true)
      .attributeModifier(
        this.shellStore.reducedMotion ? THUMB_PRESS_REDUCED_MOD : THUMB_PRESS_MOTION_MOD
      )
      .animation(
        OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.shellStore.reducedMotion)
      )
      .hoverEffect(HoverEffect.Highlight)
      .accessibilityText($r('app.string.stage_preview_image', this.badge.label))
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.openGalleryLightbox();
      })
    } else if (this.canRetryLoad) {
      Row({ space: 4 }) {
        SymbolGlyph($r('sys.symbol.picture'))
          .fontSize(12)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.iconSecondary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)
        Text(this.badge.label)
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(EllipsisMode.CENTER)
          .flexShrink(1)
        SymbolGlyph($r('sys.symbol.arrow_clockwise'))
          .fontSize(11)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.fgMuted])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)
      }
      .constraintSize({ maxWidth: 180, minHeight: OrbitTokens.CONTROL_PILL_SM })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .attributeModifier(CHIP_PRESS_BG_MOD)
      .hoverEffect(HoverEffect.Highlight)
      .responseRegion(COMPACT_PILL_HIT_REGION)
      .alignItems(VerticalAlign.Center)
      .accessibilityText(this.badge.label)
      .accessibilityDescription($r('app.string.common_retry'))
      .onClick((): void => {
        this.retryLoad();
      })
    } else {
      Row({ space: 4 }) {
        SymbolGlyph($r('sys.symbol.picture'))
          .fontSize(12)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.iconSecondary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)
        Text(this.badge.label)
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(EllipsisMode.CENTER)
          .flexShrink(1)
      }
      .constraintSize({ maxWidth: 180, minHeight: OrbitTokens.CONTROL_PILL_SM })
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
@ReusableV2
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
  @Param onTapSource: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;
  private readonly bodyTextController: TextController = new TextController();
  private readonly imageStripScroller: Scroller = new Scroller();
  private lastMeasuredWidthVp: number = -1;
  private lastMeasuredText: string = '';

  @Local private promptExpanded: boolean = false;
  @Local private measuredOverflow: boolean | null = null;
  @Local private bodyWidthVp: number = 0;
  @Local private bodyHeightVp: number = 0;

  private resetTransientState(): void {
    this.promptExpanded = false;
    this.measuredOverflow = null;
    this.bodyWidthVp = 0;
    this.bodyHeightVp = 0;
    this.lastMeasuredWidthVp = -1;
    this.lastMeasuredText = '';
    try {
      this.imageStripScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Scroller may not be attached when `< 5` image badges are mounted.
    }
  }

  aboutToRecycle(): void {
    this.resetTransientState();
  }

  aboutToReuse(): void {
    this.resetTransientState();
  }

  @Monitor('displayText', 'promptSeq', 'slashDirective')
  onPromptDisplayChanged(_mon: IMonitor): void {
    this.resetTransientState();
  }

  @Computed
  get isLongPromptHeuristic(): boolean {
    const body: string = this.trimmedBody;
    if (body.length === 0) {
      return false;
    }
    if (body.length > 220) {
      return true;
    }
    let newlines: number = 0;
    for (let i = 0; i < body.length; i++) {
      if (body.charCodeAt(i) === 10) {
        newlines += 1;
        if (newlines >= PROMPT_COLLAPSED_MAX_LINES) {
          return true;
        }
      }
    }
    return false;
  }

  @Computed
  get isLongPrompt(): boolean {
    if (this.measuredOverflow !== null) {
      return this.measuredOverflow;
    }
    return this.isLongPromptHeuristic;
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

  private measureTextExceedsCollapsedLines(body: string, widthVp: number): boolean {
    const measureUtils = this.getUIContext().getMeasureUtils();
    const optsClamped: MeasureOptions = {
      textContent: body,
      constraintWidth: widthVp + 0.5,
      fontSize: OrbitTokens.FONT_BODY,
      fontWeight: FontWeight.Normal,
      letterSpacing: 0.1,
      lineHeight: OrbitTokens.LINE_HEIGHT_BUBBLE,
      textAlign: TextAlign.Start,
      wordBreak: WordBreak.BREAK_WORD,
      overflow: TextOverflow.Ellipsis,
      maxLines: PROMPT_COLLAPSED_MAX_LINES
    };
    const optsExtra: MeasureOptions = {
      textContent: body,
      constraintWidth: widthVp + 0.5,
      fontSize: OrbitTokens.FONT_BODY,
      fontWeight: FontWeight.Normal,
      letterSpacing: 0.1,
      lineHeight: OrbitTokens.LINE_HEIGHT_BUBBLE,
      textAlign: TextAlign.Start,
      wordBreak: WordBreak.BREAK_WORD,
      overflow: TextOverflow.Ellipsis,
      maxLines: PROMPT_COLLAPSED_MAX_LINES + 1
    };
    const hClamped: Length | undefined = measureUtils.measureTextSize(optsClamped).height;
    const hExtra: Length | undefined = measureUtils.measureTextSize(optsExtra).height;
    if (typeof hClamped === 'number' && typeof hExtra === 'number') {
      return hExtra > hClamped + 2;
    }
    return this.isLongPromptHeuristic;
  }

  private updateBodyOverflow(newArea: Area): void {
    const widthVal: Length = newArea.width;
    const heightVal: Length = newArea.height;
    if (typeof widthVal !== 'number' || !Number.isFinite(widthVal) || widthVal <= 0) {
      return;
    }
    const body: string = this.trimmedBody;
    if (body.length === 0) {
      this.measuredOverflow = false;
      this.bodyWidthVp = 0;
      this.bodyHeightVp = 0;
      this.lastMeasuredWidthVp = widthVal;
      this.lastMeasuredText = body;
      return;
    }
    const heightVp: number = (typeof heightVal === 'number' && Number.isFinite(heightVal) && heightVal > 0)
      ? heightVal
      : 0;
    const widthStable: boolean = Math.abs(widthVal - this.lastMeasuredWidthVp) < 0.5;
    if (widthStable && body === this.lastMeasuredText && this.measuredOverflow !== null) {
      if (
        this.measuredOverflow &&
        !this.promptExpanded &&
        heightVp > 0 &&
        Math.abs(heightVp - this.bodyHeightVp) >= 0.5
      ) {
        this.bodyHeightVp = heightVp;
      }
      return;
    }
    this.lastMeasuredWidthVp = widthVal;
    this.lastMeasuredText = body;

    let overflow: boolean = this.isLongPromptHeuristic;
    let measuredLines: number = 0;
    try {
      measuredLines = this.bodyTextController.getLayoutManager().getLineCount();
      if (measuredLines > PROMPT_COLLAPSED_MAX_LINES) {
        overflow = true;
      } else if (measuredLines > 0 && measuredLines < PROMPT_COLLAPSED_MAX_LINES) {
        overflow = false;
      } else if (measuredLines === PROMPT_COLLAPSED_MAX_LINES) {
        const isClamped: boolean = this.isLongPrompt && !this.promptExpanded;
        overflow = isClamped ? this.measureTextExceedsCollapsedLines(body, widthVal) : false;
      }
    } catch (_err) {
      overflow = this.isLongPromptHeuristic;
    }

    this.measuredOverflow = overflow;
    if (overflow) {
      this.bodyWidthVp = widthVal;
      if (!this.promptExpanded && heightVp > 0) {
        this.bodyHeightVp = measuredLines > PROMPT_COLLAPSED_MAX_LINES
          ? Math.floor((heightVp * PROMPT_COLLAPSED_MAX_LINES) / measuredLines)
          : heightVp;
      }
    } else {
      this.bodyWidthVp = 0;
      this.bodyHeightVp = 0;
    }
  }

  private togglePromptExpanded(): void {
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.shellStore.reducedMotion,
      (): void => {
        this.promptExpanded = !this.promptExpanded;
      }
    );
    this.store.triggerHapticPreset('selection');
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
    const byPath = nonBlankPath(badge.path);
    const target = byPath.length > 0 ? byPath : nonBlankPath(badge.label);
    return target.length > 0;
  }

  private openAttachmentBadge(badge: PromptBadgeDto): void {
    const byPath = nonBlankPath(badge.path);
    const target = byPath.length > 0 ? byPath : nonBlankPath(badge.label);
    if (target.length === 0) {
      return;
    }
    const cleanTarget = target.startsWith('@') ? target.substring(1) : target;
    const effHost = this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
    const effCwd = resolveScopedCwd(effHost, this.cwd, this.store.selectedHostId, this.store.activeCwd);
    if (effHost.length > 0) {
      this.store.openSidePanelFileTab(effHost, effCwd.length > 0 ? effCwd : '~', cleanTarget);
      this.store.triggerHapticPreset('selection');
    }
  }

  private confirmRewindToPrompt(): void {
    if (this.promptSeq <= 0) {
      return;
    }
    const seq: number = this.promptSeq;
    const expectedHostId: string = this.hostId.trim().length > 0
      ? this.hostId.trim()
      : this.store.selectedHostId.trim();
    const expectedAgentId: string = this.agentId.trim().length > 0
      ? this.agentId.trim()
      : this.store.selectedAgentId.trim();
    if (expectedHostId.length === 0 || expectedAgentId.length === 0) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: $r('app.string.stage_rewind_title'),
      message: $r('app.string.stage_rewind_message'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      buttons: [
        {
          value: $r('app.string.action_cancel'),
          fontColor: ORBIT_COLOR.fgSecondary,
          action: (): void => {}
        },
        {
          value: $r('app.string.stage_rewind_messages_only'),
          fontColor: ORBIT_COLOR.fgPrimary,
          action: (): void => {
            if (
              this.store.selectedHostId.trim() !== expectedHostId ||
              this.store.selectedAgentId.trim() !== expectedAgentId
            ) {
              return;
            }
            void this.store.rewindAgent(seq, false);
          }
        },
        {
          value: $r('app.string.stage_rewind_restore_files'),
          fontColor: ORBIT_COLOR.statusDanger,
          action: (): void => {
            if (
              this.store.selectedHostId.trim() !== expectedHostId ||
              this.store.selectedAgentId.trim() !== expectedAgentId
            ) {
              return;
            }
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
        .fontFeature('"tnum" 1')
    } else if (this.promptTimestamp.kind === 'mins') {
      Text($r('app.string.stage_time_mins_ago', this.promptTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    } else if (this.promptTimestamp.kind === 'hours') {
      Text($r('app.string.stage_time_hours_ago', this.promptTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    } else if (this.promptTimestamp.kind === 'days') {
      Text($r('app.string.stage_time_days_ago', this.promptTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    } else if (this.promptTimestamp.kind === 'date' && this.promptTimestamp.dateText.length > 0) {
      Text(this.promptTimestamp.dateText)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    }
  }

  @Builder
  private renderAttachmentBadge(badge: PromptBadgeDto) {
    if (this.isClickableFileBadge(badge)) {
      Row({ space: 5 }) {
        OrbitIcon({
          icon: this.badgeDisplaySymbol(badge.kind, badge.label),
          iconSize: 12,
          iconColor: ORBIT_COLOR.iconSecondary
        })
        Text(badge.label)
          .attributeModifier(
            this.isMonoAttachmentKind(badge.kind)
              ? CHIP_MONO_TEXT_MOD
              : orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium)
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(EllipsisMode.CENTER)
          .flexShrink(1)
      }
      .constraintSize({ maxWidth: '100%', minHeight: OrbitTokens.CONTROL_PILL_SM })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .attributeModifier(CHIP_PRESS_BG_MOD)
      .hoverEffect(HoverEffect.Highlight)
      .responseRegion(COMPACT_PILL_HIT_REGION)
      .alignItems(VerticalAlign.Center)
      .onClick((): void => {
        this.openAttachmentBadge(badge);
      })
    } else {
      Row({ space: 5 }) {
        OrbitIcon({
          icon: this.badgeDisplaySymbol(badge.kind, badge.label),
          iconSize: 12,
          iconColor: ORBIT_COLOR.iconSecondary
        })
        Text(badge.label)
          .attributeModifier(
            this.isMonoAttachmentKind(badge.kind)
              ? CHIP_MONO_TEXT_MOD
              : orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium)
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(
            badge.kind === 'file' || badge.kind === 'quote'
              ? EllipsisMode.CENTER
              : EllipsisMode.END
          )
          .flexShrink(1)
      }
      .constraintSize({ maxWidth: '100%', minHeight: OrbitTokens.CONTROL_PILL_SM })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .alignItems(VerticalAlign.Center)
    }
  }

  @Builder
  private renderBubbleInner() {
    // Non-image context & attachment badges inside the top of the bubble (Desktop parity)
    if (this.separated.attachmentBadges.length === 1) {
      this.renderAttachmentBadge(this.separated.attachmentBadges[0])
    } else if (this.separated.attachmentBadges.length > 1) {
      Flex({
        wrap: FlexWrap.Wrap,
        alignItems: ItemAlign.Center,
        space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) }
      }) {
        ForEach(
          this.separated.attachmentBadges,
          (badge: PromptBadgeDto, _idx: number): void => {
            this.renderAttachmentBadge(badge)
          },
          (badge: PromptBadgeDto, idx: number): string =>
            `pb_${badge.kind}_${badge.path ?? ''}_${badge.label}_${idx}`
        )
      }
      .constraintSize({ maxWidth: '100%' })
    }

    if (this.separated.slashDirective.length > 0) {
      Text(this.separated.slashDirective)
        .attributeModifier(SLASH_MONO_TEXT_MOD)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: '100%' })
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
      Stack({ alignContent: Alignment.BottomStart }) {
        Text(this.trimmedBody, { controller: this.bodyTextController })
          .attributeModifier(orbitTextBody(ORBIT_COLOR.fgPrimary))
          .lineHeight(OrbitTokens.LINE_HEIGHT_BUBBLE)
          .letterSpacing(0.1)
          .wordBreak(WordBreak.BREAK_WORD)
          .copyOption(CopyOptions.LocalDevice)
          .textAlign(TextAlign.Start)
          .maxLines(
            this.isLongPrompt && !this.promptExpanded
              ? PROMPT_COLLAPSED_MAX_LINES
              : PROMPT_EXPANDED_MAX_LINES
          )
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .onAreaChange((_oldArea: Area, newArea: Area): void => {
            this.updateBodyOverflow(newArea);
          })

        if (this.isLongPrompt && this.bodyWidthVp > 0) {
          Column()
            .width(this.bodyWidthVp)
            .height(PROMPT_BODY_FADE_VEIL_HEIGHT_VP)
            .hitTestBehavior(HitTestMode.None)
            .linearGradient({
              direction: GradientDirection.Bottom,
              colors: PROMPT_BODY_FADE_VEIL_COLORS
            })
            .opacity(this.promptExpanded ? 0 : 1)
            .animation(
              OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
            )
        }

        // Only collapsed long prompts accept body-surface tap to expand; when expanded this
        // overlay unmounts so native `CopyOptions.LocalDevice` text selection has zero competition.
        if (this.isLongPrompt && !this.promptExpanded && this.bodyWidthVp > 0 && this.bodyHeightVp > 0) {
          Column()
            .width(this.bodyWidthVp)
            .height(this.bodyHeightVp)
            .backgroundColor(Color.Transparent)
            .accessibilityText($r('app.string.stage_show_more'))
            .onClick((): void => {
              this.togglePromptExpanded();
            })
        }
      }

      if (this.isLongPrompt) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Text(
            this.promptExpanded
              ? $r('app.string.stage_show_less')
              : $r('app.string.stage_show_more')
          )
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
        .padding({
          left: OrbitTokens.SPACE_SM,
          right: OrbitTokens.SPACE_SM,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .margin({ left: -OrbitTokens.SPACE_SM })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .attributeModifier(TRANSPARENT_PRESS_BG_MOD)
        .hoverEffect(HoverEffect.Highlight)
        .responseRegion(COMPACT_PILL_HIT_REGION)
        .onClick((): void => {
          this.togglePromptExpanded();
        })
      }
    }
  }

  build() {
    if (this.hasAnyVisibleContent) {
      Column({ space: 0 }) {
        if (this.sourceLabel.trim().length > 0) {
          if (this.canNavigateSource) {
            Row({ space: 4 }) {
              OrbitIcon({
                icon: this.sourceProvenanceIcon(),
                iconSize: 11,
                iconColor: ORBIT_COLOR.fgMuted
              })
              Text($r('app.string.stage_from_source', this.sourceLabel.trim()))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
              SymbolGlyph($r('sys.symbol.arrow_up_right'))
                .fontSize(11)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
            }
            .constraintSize({ maxWidth: '86%' })
            .padding({
              left: OrbitTokens.SPACE_XS,
              right: OrbitTokens.SPACE_XS,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .margin({ right: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
            .borderRadius(OrbitTokens.RADIUS_SM)
            .attributeModifier(TRANSPARENT_PRESS_BG_MOD)
            .hoverEffect(HoverEffect.Highlight)
            .responseRegion(SOURCE_LABEL_HIT_REGION)
            .alignItems(VerticalAlign.Center)
            .onClick((): void => {
              this.store.triggerHapticPreset('selection');
              this.onTapSource();
            })
          } else {
            Row({ space: 4 }) {
              OrbitIcon({
                icon: this.sourceProvenanceIcon(),
                iconSize: 11,
                iconColor: ORBIT_COLOR.fgMuted
              })
              Text($r('app.string.stage_from_source', this.sourceLabel.trim()))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
            }
            .constraintSize({ maxWidth: '86%' })
            .padding({
              left: OrbitTokens.SPACE_XS,
              right: OrbitTokens.SPACE_XS,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .margin({ right: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
            .alignItems(VerticalAlign.Center)
          }
        }

        // Right-aligned 56x56vp rounded-12 image thumbnails cleanly ABOVE the bubble (Desktop parity)
        if (this.separated.imageBadges.length >= PROMPT_IMAGE_HORIZONTAL_THRESHOLD) {
          Scroll(this.imageStripScroller) {
            Row({ space: 6 }) {
              ForEach(
                this.separated.imageBadges,
                (badge: PromptBadgeDto, idx: number): void => {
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
            .alignItems(VerticalAlign.Center)
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .constraintSize({ maxWidth: '86%' })
          .margin({ bottom: this.hasBubbleContent ? 6 : 0 })
          .onTouch((event: TouchEvent): void => {
            handleOrbitHorizontalScrollTouch(event, this.imageStripScroller);
          })
          .onWillScroll(
            (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
              handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.imageStripScroller);
            }
          )
          .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
            handleOrbitHorizontalDidScroll(xOffset, scrollState);
          })
        } else if (this.separated.imageBadges.length > 0) {
          Flex({
            wrap: FlexWrap.Wrap,
            justifyContent: FlexAlign.End,
            alignItems: ItemAlign.Center,
            space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) }
          }) {
            ForEach(
              this.separated.imageBadges,
              (badge: PromptBadgeDto, idx: number): void => {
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
          if (!this.isLongPrompt && this.canNavigateSource) {
            Column({ space: 6 }) {
              this.renderBubbleInner()
            }
            .padding({
              left: 14,
              right: 14,
              top: 10,
              bottom: 10
            })
            .borderRadius(OrbitTokens.RADIUS_XL)
            .attributeModifier(USER_BUBBLE_SURFACE_MOD)
            .constraintSize({ maxWidth: '86%' })
            .alignItems(HorizontalAlign.Start)
            .clip(true)
            .onClick((): void => {
              this.store.triggerHapticPreset('selection');
              this.onTapSource();
            })
          } else {
            Column({ space: 6 }) {
              this.renderBubbleInner()
            }
            .padding({
              left: 14,
              right: 14,
              top: 10,
              bottom: 10
            })
            .borderRadius(OrbitTokens.RADIUS_XL)
            .attributeModifier(USER_BUBBLE_SURFACE_MOD)
            .constraintSize({ maxWidth: '86%' })
            .alignItems(HorizontalAlign.Start)
            .clip(true)
          }
        }

        // Quiet right-aligned user prompt action bar below bubble (timestamp + Copy + Undo)
        if (this.showActions && (this.promptTimestamp.kind !== 'none' || this.copyPayload.length > 0 || (this.canRewind && this.promptSeq > 0))) {
          Row({ space: OrbitTokens.SPACE_MD }) {
            if (this.promptTimestamp.kind !== 'none') {
              this.renderPromptTimestamp()
            }

            if (this.copyPayload.length > 0) {
              OrbitCopyIconButton({
                content: this.copyPayload,
                toastLabel: $r('app.string.stage_copied_prompt'),
                accessibilityLabel: $r('app.string.action_copy'),
                buttonSize: OrbitTokens.CONTROL_PILL_SM,
                minHitSize: OrbitTokens.HIT_COMPACT,
                hitRegion: PROMPT_ACTION_HIT_REGION,
                iconSize: 14,
                iconColor: ORBIT_COLOR.fgMuted
              })
                .responseRegion(PROMPT_ACTION_HIT_REGION)
            }

            if (this.canRewind && this.promptSeq > 0) {
              Button({ type: ButtonType.Circle, stateEffect: true }) {
                SymbolGlyph($r('sys.symbol.undo'))
                  .fontSize(14)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.fgMuted])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(OrbitTokens.CONTROL_PILL_SM)
              .height(OrbitTokens.CONTROL_PILL_SM)
              .responseRegion(PROMPT_ACTION_HIT_REGION)
              .padding(0)
              .backgroundColor(Color.Transparent)
              .hoverEffect(HoverEffect.Highlight)
              .accessibilityText($r('app.string.stage_undo_to_here'))
              .onClick((): void => {
                this.store.triggerHapticPreset('selection');
                this.confirmRewindToPrompt();
              })
            }
          }
          .padding({ top: 6, right: OrbitTokens.SPACE_SM })
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.End)
    }
  }
}
