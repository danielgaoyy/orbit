import { common } from '@kit.AbilityKit';
import { LengthMetrics, MeasureOptions } from '@kit.ArkUI';
import {
  PromptBadgeDto,
  RewindPreviewDto,
  nonBlankPath,
  resolveScopedCwd
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitModalRoute, OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitGlyph, OrbitSymbolSource } from '../../theme/OrbitSymbolFont';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitInteractiveRowModifier,
  OrbitTextModifier,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitTextBody,
  orbitTextMeta,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitIcon } from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe,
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
  formatRelativeTimestampParts,
  visibleAgentMessageDeliveryStatus
} from './StageFoldLogic';
import { parseStageLinkTarget } from './StageLinkLogic';
import {
  PROMPT_COLLAPSED_MAX_LINES,
  SeparatedPromptBadges,
  isLongPromptHeuristic,
  separatePromptBadges,
  stripDuplicatedLeadingDirective
} from './StagePromptLogic';

export {
  PROMPT_COLLAPSED_MAX_LINES,
  SeparatedPromptBadges,
  isLongPromptHeuristic,
  separatePromptBadges,
  stripDuplicatedLeadingDirective
};

const PROMPT_IMAGE_THUMB_SIZE_VP: number = 56;
const PROMPT_IMAGE_THUMB_DECODE_VP: number = PROMPT_IMAGE_THUMB_SIZE_VP * 2;
const PROMPT_IMAGE_HORIZONTAL_THRESHOLD: number = 5;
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

// Wrapped Flex pills are 28vp tall with 6vp cross-axis gap: +/-3vp vertical bleed (34vp total)
// expands hit area without overlapping adjacent rows.
const WRAPPED_PILL_HIT_REGION: Rectangle = {
  x: 0,
  y: -3,
  width: '100%',
  height: OrbitTokens.CONTROL_PILL_SM + 6
};

const SOURCE_LABEL_HIT_REGION: Rectangle = {
  x: 0,
  y: -8,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

interface OrbitPendingGalleryImageLoad {
  index: number;
  path: string;
}

function shortenPromptSourceAgentId(agentId: string): string {
  const clean: string = agentId.trim();
  if (clean.length <= 14) {
    return clean;
  }
  return `${clean.slice(0, 12)}…`;
}

// Cached static text/press modifiers (zero `@Trace store.palette` read, zero per-build alloc).
// Bubble elevation itself reuses `OrbitTheme.raisedCard(ORBIT_COLOR)` (pre-7a0cb109 quiet shadow:
// dual-mode `$r('app.color.orbit_shadow_raised')`, 8vp radius, 1vp Y-offset, zero `@Trace` read).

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

  @Local private thumbStatus: 'loading' | 'ready' | 'too_large' | 'fallback' = 'loading';
  @Local private imageUri: string = '';
  @Local private resolvedPath: string = '';
  @Local private isLocalSeed: boolean = false;
  @Local private canRetryLoad: boolean = false;

  private loadSeq: number = 0;
  private disposed: boolean = false;
  private cachePath: string = '';
  private cacheCwd: string = '~';
  private lastResolvedTargetKey: string = '';
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  aboutToAppear(): void {
    this.disposed = false;
    this.resolveAndLoad(false);
  }

  aboutToRecycle(): void {
    this.disposed = true;
    this.loadSeq += 1;
    this.lastResolvedTargetKey = '';
  }

  aboutToReuse(): void {
    this.disposed = false;
    this.resolveAndLoad(false);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.loadSeq += 1;
    this.lastResolvedTargetKey = '';
  }

  @Monitor('badge', 'hostId', 'agentId', 'cwd', 'imageIndex', 'cleanText')
  onTargetChanged(_mon: IMonitor): void {
    this.resolveAndLoad(false);
  }

  private resolveEffectiveHostId(): string {
    const clean: string = this.hostId.trim();
    return clean.length > 0 ? clean : this.store.selectedHostId.trim();
  }

  private resolveEffectiveCwd(): string {
    const resolved: string = resolveScopedCwd(
      this.resolveEffectiveHostId(),
      this.cwd,
      this.store.selectedHostId,
      this.store.activeCwd
    );
    return resolved.length > 0 ? resolved : '~';
  }

  private resolveAndLoad(skipLocalSeed: boolean): void {
    const effHost: string = this.resolveEffectiveHostId();
    const effCwd: string = this.resolveEffectiveCwd();
    const effAgent: string | null = this.agentId.trim().length > 0 ? this.agentId.trim() : null;
    const rawBadgePath: string = nonBlankPath(this.badge.path);
    const targetKey: string = `${effHost}|${effCwd}|${effAgent ?? ''}|${rawBadgePath}|${this.badge.label}|${this.imageIndex}|${this.cleanText.length}`;
    if (!skipLocalSeed && targetKey === this.lastResolvedTargetKey) {
      return;
    }
    this.lastResolvedTargetKey = targetKey;
    this.loadSeq += 1;
    const seq: number = this.loadSeq;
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
      const cached: OrbitPromptImageEntry | null = getCachedPromptImage(effHost, effPath, effCwd);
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
          if (cached.detailStatus === 'too_large') {
            this.thumbStatus = 'too_large';
            this.imageUri = '';
            this.resolvedPath = effPath;
            this.isLocalSeed = false;
            this.canRetryLoad = false;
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
        } else if (entry.detailStatus === 'too_large') {
          this.thumbStatus = 'too_large';
          this.imageUri = '';
          this.resolvedPath = entry.resolvedPath;
          this.isLocalSeed = false;
          this.canRetryLoad = false;
        } else {
          this.thumbStatus = 'fallback';
          this.imageUri = '';
          this.isLocalSeed = false;
          this.canRetryLoad = effHost.length > 0 && effPath.length > 0;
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
    this.canRetryLoad = false;
  }

  private retryLoad(): void {
    if (this.thumbStatus === 'too_large') {
      return;
    }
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
    const totalCount: number = this.allImageBadges.length;
    if (totalCount <= 1) {
      this.store.openImageViewerModal(this.imageUri, this.badge.label);
      return;
    }

    const effHost: string = this.resolveEffectiveHostId();
    const effCwd: string = this.resolveEffectiveCwd();
    const effAgent: string | null = this.agentId.trim().length > 0 ? this.agentId.trim() : null;
    const targetIdx: number = Math.max(0, Math.min(totalCount - 1, this.imageIndex));
    const slotUris: string[] = [];
    const slotLabels: string[] = [];
    const pendingLoads: OrbitPendingGalleryImageLoad[] = [];
    let hasEmptySlot: boolean = false;

    for (let i = 0; i < totalCount; i++) {
      const sibling: PromptBadgeDto = this.allImageBadges[i];
      if (i === targetIdx) {
        slotUris.push(this.imageUri);
        slotLabels.push(this.badge.label);
        continue;
      }
      const sibRawPath: string = nonBlankPath(sibling.path);
      const sibRecent = sibRawPath.length === 0
        ? lookupRecentSentTurnImage(effHost, effAgent, this.cleanText, i, sibling.label)
        : null;
      const sibPath: string = sibRawPath.length > 0
        ? sibRawPath
        : (sibRecent !== null ? nonBlankPath(sibRecent.path) : '');
      const cachedSib: OrbitPromptImageEntry | null = sibPath.length > 0 && effHost.length > 0
        ? getCachedPromptImage(effHost, sibPath, effCwd)
        : null;
      const sibUri: string = cachedSib !== null && cachedSib.status === 'ready'
        ? cachedSib.uri
        : (sibRecent !== null && sibRecent.localUri !== null ? sibRecent.localUri : '');
      slotUris.push(sibUri);
      slotLabels.push(sibling.label);
      if (sibUri.length === 0) {
        hasEmptySlot = true;
        if (
          sibPath.length > 0 &&
          effHost.length > 0 &&
          (cachedSib === null || cachedSib.detailStatus !== 'too_large')
        ) {
          pendingLoads.push({ index: i, path: sibPath });
        }
      }
    }

    if (!hasEmptySlot) {
      // All sibling URIs are already ready: store opens gallery and fires the single selection haptic.
      this.store.openImageGalleryModal(slotUris, slotLabels, targetIdx);
      return;
    }

    // Preserve all gallery slots and the original `targetIdx` immediately (avoiding `1/1` collapse
    // while siblings are still fetching) because `store.openImageGalleryModal` strips empty URIs.
    const capturedImageUri: string = this.imageUri;
    const capturedBadgeLabel: string = this.badge.label;
    let liveUris: string[] = slotUris.slice();
    const initialRoute: OrbitModalRoute = {
      kind: 'image_viewer',
      imageUri: capturedImageUri,
      imageLabel: capturedBadgeLabel,
      imageGalleryUris: liveUris,
      imageGalleryLabels: slotLabels,
      imageGalleryIndex: targetIdx
    };
    const presId: number = this.shellStore.openModal(initialRoute);
    this.store.triggerHapticPreset('selection');

    for (let i = 0; i < pendingLoads.length; i++) {
      const pending: OrbitPendingGalleryImageLoad = pendingLoads[i];
      void loadPromptImage(effHost, effCwd, pending.path).then((entry: OrbitPromptImageEntry): void => {
        if (entry.status !== 'ready' || entry.uri.length === 0) {
          return;
        }
        if (
          !this.shellStore.isLightboxPresented ||
          this.shellStore.activeLightboxPresentationId !== presId
        ) {
          return;
        }
        const nextUris: string[] = liveUris.slice();
        nextUris[pending.index] = entry.uri;
        liveUris = nextUris;
        const activeRoute: OrbitModalRoute | null = this.shellStore.modalRoute;
        const rawIdx: number = (
          activeRoute !== null &&
          activeRoute.imageGalleryIndex !== undefined
        )
          ? activeRoute.imageGalleryIndex
          : targetIdx;
        const currentIdx: number = Math.max(0, Math.min(liveUris.length - 1, rawIdx));
        this.shellStore.modalRoute = {
          kind: 'image_viewer',
          imageUri: liveUris[currentIdx].length > 0 ? liveUris[currentIdx] : capturedImageUri,
          imageLabel: currentIdx < slotLabels.length ? slotLabels[currentIdx] : capturedBadgeLabel,
          imageGalleryUris: liveUris,
          imageGalleryLabels: slotLabels,
          imageGalleryIndex: currentIdx
        };
      }).catch((_err: Object): void => {
        // Best-effort sibling gallery preload
      });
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
          .symbolEffect(
            THUMB_LOADING_PULSE_EFFECT,
            !this.shellStore.reducedMotion && !this.store.isAppInBackground
          )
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
        guardClickAgainstDrawerSwipe((): void => {
          this.openGalleryLightbox();
        });
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
    } else if (this.thumbStatus === 'too_large') {
      // Steady 56x56vp non-retryable tile when image exceeds daemon read limit (`truncated === true`).
      Column({ space: 2 }) {
        SymbolGlyph($r('sys.symbol.picture'))
          .fontSize(15)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.fgMuted])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Text($r('app.string.stage_image_too_large_short'))
          .fontSize(9)
          .fontWeight(FontWeight.Medium)
          .fontColor(ORBIT_COLOR.fgMuted)
          .minFontScale(0.85)
          .maxFontScale(1.1)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .lineHeight(11)
      }
      .width(PROMPT_IMAGE_THUMB_SIZE_VP)
      .height(PROMPT_IMAGE_THUMB_SIZE_VP)
      .padding({ left: 4, right: 4 })
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .accessibilityText(this.badge.label)
      .accessibilityDescription($r('app.string.stage_image_too_large_short'))
    } else if (this.canRetryLoad) {
      // Steady 56x56vp retry tile (zero 56<->28vp layout shift on transient load failures).
      Column({ space: 3 }) {
        SymbolGlyph($r('sys.symbol.arrow_clockwise'))
          .fontSize(15)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.iconSecondary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Text($r('app.string.common_retry'))
          .fontSize(9)
          .fontWeight(FontWeight.Medium)
          .fontColor(ORBIT_COLOR.fgSecondary)
          .minFontScale(0.85)
          .maxFontScale(1.1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
      }
      .width(PROMPT_IMAGE_THUMB_SIZE_VP)
      .height(PROMPT_IMAGE_THUMB_SIZE_VP)
      .padding({ left: 4, right: 4 })
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .attributeModifier(CHIP_PRESS_BG_MOD)
      .hoverEffect(HoverEffect.Highlight)
      .accessibilityText(this.badge.label)
      .accessibilityDescription($r('app.string.common_retry'))
      .onClick((): void => {
        guardClickAgainstDrawerSwipe((): void => {
          this.retryLoad();
        });
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
    } else {
      // Steady 56x56vp unavailable tile.
      Column({ space: 2 }) {
        SymbolGlyph($r('sys.symbol.picture'))
          .fontSize(15)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.fgFaint])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Text(this.badge.label)
          .fontSize(9)
          .fontWeight(FontWeight.Medium)
          .fontColor(ORBIT_COLOR.fgMuted)
          .minFontScale(0.85)
          .maxFontScale(1.1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(EllipsisMode.CENTER)
          .textAlign(TextAlign.Center)
      }
      .width(PROMPT_IMAGE_THUMB_SIZE_VP)
      .height(PROMPT_IMAGE_THUMB_SIZE_VP)
      .padding({ left: 4, right: 4 })
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .accessibilityText(this.badge.label)
    }
  }
}

/**
 * Desktop-aligned right-aligned human prompt bubble rendered by `StagePromptRow`:
 * - Right-aligned `56×56vp` rounded-12 image thumbnails cleanly ABOVE the bubble (with tap-to-Lightbox gallery).
 * - Non-image context & attachment badges rendered INSIDE the top of the bubble (with clickable files).
 * - Elevated `.prompt-bubble-surface` styling (`userBubble` + hairline border + subtle shadow).
 * - Optional quiet right-aligned action row below (`timestamp` + `Copy` + `Undo / Rewind`).
 */
@ReusableV2
@ComponentV2
export struct StagePromptBubble {
  @Param itemModel: OrbitTimelineItemModel | null = null;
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
  @Param showDelegatedSource: boolean = false;
  @Param sourceAgentId: string = '';
  @Param sourceHostId: string = '';
  @Param sourceTitle: string = '';
  @Param deliveryStatus: string = '';
  @Event onBeforeCollapse: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;
  private readonly bodyTextController: TextController = new TextController();
  private readonly imageStripScroller: Scroller = new Scroller();
  private lastMeasuredWidthVp: number = -1;
  private lastMeasuredText: string = '';
  private lastMeasuredFontScale: number = -1;
  private disposed: boolean = false;
  private rewindDialogSeq: number = 0;

  @Local private localPromptExpanded: boolean = false;
  @Local private measuredOverflow: boolean | null = null;
  @Local private bodyFontScale: number = 1.0;
  @Local private imageStripAtEnd: boolean = false;
  @Local private rewindPreviewBusy: boolean = false;

  private resolveClampedBodyFontScale(): number {
    try {
      const rawCtx = this.getUIContext().getHostContext();
      if (rawCtx !== undefined) {
        const uiAbilityCtx: common.UIAbilityContext = rawCtx as common.UIAbilityContext;
        const rawScale: number | undefined = uiAbilityCtx.config?.fontSizeScale;
        if (rawScale !== undefined && Number.isFinite(rawScale) && rawScale > 0) {
          return Math.max(0.85, Math.min(OrbitTokens.MAX_FONT_SCALE_BODY, rawScale));
        }
      }
    } catch (_err) {
      // Fall back to default unscaled body metrics when host context is unavailable.
    }
    return 1.0;
  }

  private resetTransientState(): void {
    // Only reset fallback local flag; `itemModel.promptExpanded` persists across scroll recycle.
    this.localPromptExpanded = false;
    this.measuredOverflow = null;
    this.lastMeasuredWidthVp = -1;
    this.lastMeasuredText = '';
    this.lastMeasuredFontScale = -1;
    this.imageStripAtEnd = false;
    try {
      this.imageStripScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Scroller may not be attached when `< 5` image badges are mounted.
    }
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.bodyFontScale = this.resolveClampedBodyFontScale();
  }

  aboutToRecycle(): void {
    this.disposed = true;
    this.rewindDialogSeq += 1;
    this.rewindPreviewBusy = false;
    this.resetTransientState();
  }

  aboutToReuse(): void {
    this.disposed = false;
    this.rewindPreviewBusy = false;
    this.bodyFontScale = this.resolveClampedBodyFontScale();
    this.resetTransientState();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.rewindDialogSeq += 1;
    this.rewindPreviewBusy = false;
  }

  // Intentionally omits `promptSeq` so optimistic -> server sequence reconciliation never
  // discards measured overflow state or collapses an expanded prompt bubble.
  @Monitor('displayText', 'slashDirective')
  onPromptDisplayChanged(_mon: IMonitor): void {
    this.resetTransientState();
  }

  @Computed
  get isPromptExpanded(): boolean {
    return this.itemModel !== null ? this.itemModel.promptExpanded : this.localPromptExpanded;
  }

  private setPromptExpanded(expanded: boolean): void {
    if (this.itemModel !== null) {
      this.itemModel.promptExpanded = expanded;
    } else {
      this.localPromptExpanded = expanded;
    }
  }

  @Computed
  get isUndoDisabled(): boolean {
    return this.store.rewindInFlight || this.rewindPreviewBusy;
  }

  @Computed
  get promptLongHeuristic(): boolean {
    return isLongPromptHeuristic(
      this.trimmedBody,
      this.shellStore.windowWidthVp,
      this.bodyFontScale,
      PROMPT_COLLAPSED_MAX_LINES
    );
  }

  @Computed
  get isLongPrompt(): boolean {
    if (this.measuredOverflow !== null) {
      return this.measuredOverflow;
    }
    return this.promptLongHeuristic;
  }

  @Computed
  get separated(): SeparatedPromptBadges {
    const effectiveBadges: PromptBadgeDto[] = this.badges.length > 0 ? this.badges : this.inferredBadges;
    return separatePromptBadges(this.slashDirective, effectiveBadges);
  }

  @Computed
  get imageStripOverflowCount(): number {
    const count: number = this.separated.imageBadges.length;
    if (count < PROMPT_IMAGE_HORIZONTAL_THRESHOLD) {
      return 0;
    }
    return count - (PROMPT_IMAGE_HORIZONTAL_THRESHOLD - 1);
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
  get cleanSourceAgentId(): string {
    return this.sourceAgentId.trim();
  }

  @Computed
  get cleanSourceHostId(): string {
    const raw: string = this.sourceHostId.trim();
    if (raw.length > 0) {
      return raw;
    }
    const localHost: string = this.hostId.trim();
    return localHost.length > 0 ? localHost : this.store.selectedHostId.trim();
  }

  @Computed
  get resolvedSourceName(): string {
    const _rev: number = this.store.fleetStore.hostDetailRevision;
    const explicit: string = this.sourceTitle.trim();
    if (explicit.length > 0) {
      return explicit;
    }
    const sid: string = this.cleanSourceAgentId;
    if (_rev >= 0 && sid.length > 0) {
      const shost: string = this.cleanSourceHostId;
      if (shost.length > 0) {
        const card = this.store.findAgentCardOnHost(shost, sid);
        if (card !== null && card.title.trim().length > 0) {
          return card.title.trim();
        }
      }
      return shortenPromptSourceAgentId(sid);
    }
    return '';
  }

  @Computed
  get hasDelegatedSourceHeader(): boolean {
    return this.showDelegatedSource || this.resolvedSourceName.length > 0;
  }

  @Computed
  get delegatedSourceLabel(): Resource {
    const name: string = this.resolvedSourceName;
    if (name.length > 0) {
      return $r('app.string.stage_from_source', name);
    }
    return $r('app.string.stage_delegatedDirective');
  }

  @Computed
  get canNavigateToSource(): boolean {
    const sid: string = this.cleanSourceAgentId;
    if (sid.length === 0) {
      return false;
    }
    const curAgent: string = this.agentId.trim();
    return curAgent.length === 0 || sid !== curAgent;
  }

  @Computed
  get isDeliveryFailure(): boolean {
    const visible = visibleAgentMessageDeliveryStatus(this.deliveryStatus);
    return visible === 'dropped' || visible === 'failed';
  }

  @Computed
  get deliveryStatusResource(): Resource | null {
    const visible = visibleAgentMessageDeliveryStatus(this.deliveryStatus);
    if (visible === 'queued') {
      return $r('app.string.stage_delivery_queued');
    }
    if (visible === 'dropped') {
      return $r('app.string.stage_delivery_dropped');
    }
    if (visible === 'failed') {
      return $r('app.string.stage_delivery_failed');
    }
    return null;
  }

  private navigateToSourceAgent(): void {
    const targetAgent: string = this.cleanSourceAgentId;
    if (targetAgent.length === 0) {
      return;
    }
    const targetHost: string = this.cleanSourceHostId;
    this.store.triggerHapticPreset('selection');
    this.store.selectAgentOnHost(targetHost, targetAgent);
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
    const allBadges: PromptBadgeDto[] = this.badges.length > 0 ? this.badges : this.inferredBadges;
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
    const approxAgeSec: number = Math.floor((Date.now() - this.timestampMs) / 1000);
    if (approxAgeSec >= 7 * 86400) {
      return formatRelativeTimestampParts(this.timestampMs, Math.floor(Date.now() / 1000));
    }
    const nowSec: number = Math.max(Math.floor(Date.now() / 1000), this.store.liveClockMin * 60);
    return formatRelativeTimestampParts(this.timestampMs, nowSec);
  }

  private syncImageStripAtEnd(): void {
    try {
      const off: OffsetResult | undefined = this.imageStripScroller.offset();
      const atEnd: boolean = off !== undefined &&
        Number.isFinite(off.xOffset) &&
        off.xOffset > 1 &&
        this.imageStripScroller.isAtEnd();
      if (this.imageStripAtEnd !== atEnd) {
        this.imageStripAtEnd = atEnd;
      }
    } catch (_err) {
      // Ignore transient unattached scroller queries.
    }
  }

  private measureTextExceedsCollapsedLines(body: string, widthVp: number, clampedScale: number): boolean {
    const measureUtils = this.getUIContext().getMeasureUtils();
    const scaledFontSizeVp: string = `${OrbitTokens.FONT_BODY * clampedScale}vp`;
    const scaledLineHeightVp: string = `${OrbitTokens.LINE_HEIGHT_BUBBLE * clampedScale}vp`;
    const optsClamped: MeasureOptions = {
      textContent: body,
      constraintWidth: widthVp + 0.5,
      fontSize: scaledFontSizeVp,
      fontWeight: FontWeight.Normal,
      letterSpacing: 0.1,
      lineHeight: scaledLineHeightVp,
      textAlign: TextAlign.Start,
      wordBreak: WordBreak.BREAK_WORD,
      overflow: TextOverflow.Ellipsis,
      maxLines: PROMPT_COLLAPSED_MAX_LINES
    };
    const optsExtra: MeasureOptions = {
      textContent: body,
      constraintWidth: widthVp + 0.5,
      fontSize: scaledFontSizeVp,
      fontWeight: FontWeight.Normal,
      letterSpacing: 0.1,
      lineHeight: scaledLineHeightVp,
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
    return this.promptLongHeuristic;
  }

  private updateBodyOverflow(newArea: Area): void {
    const widthVal: Length = newArea.width;
    if (typeof widthVal !== 'number' || !Number.isFinite(widthVal) || widthVal <= 0) {
      return;
    }
    const clampedScale: number = this.resolveClampedBodyFontScale();
    if (Math.abs(clampedScale - this.bodyFontScale) >= 0.01) {
      this.bodyFontScale = clampedScale;
    }
    const body: string = this.trimmedBody;
    if (body.length === 0) {
      this.measuredOverflow = false;
      this.lastMeasuredWidthVp = widthVal;
      this.lastMeasuredText = body;
      this.lastMeasuredFontScale = clampedScale;
      return;
    }
    const widthStable: boolean = Math.abs(widthVal - this.lastMeasuredWidthVp) < 0.5;
    const scaleStable: boolean = Math.abs(clampedScale - this.lastMeasuredFontScale) < 0.01;
    if (widthStable && scaleStable && body === this.lastMeasuredText && this.measuredOverflow !== null) {
      return;
    }
    this.lastMeasuredWidthVp = widthVal;
    this.lastMeasuredText = body;
    this.lastMeasuredFontScale = clampedScale;

    let overflow: boolean = this.promptLongHeuristic;
    try {
      const measuredLines: number = this.bodyTextController.getLayoutManager().getLineCount();
      if (measuredLines > PROMPT_COLLAPSED_MAX_LINES) {
        overflow = true;
      } else if (measuredLines > 0 && measuredLines < PROMPT_COLLAPSED_MAX_LINES) {
        overflow = false;
      } else if (measuredLines === PROMPT_COLLAPSED_MAX_LINES) {
        const isClamped: boolean = this.isLongPrompt && !this.isPromptExpanded;
        overflow = isClamped
          ? this.measureTextExceedsCollapsedLines(body, widthVal, clampedScale)
          : false;
      }
    } catch (_err) {
      overflow = this.promptLongHeuristic;
    }

    this.measuredOverflow = overflow;
  }

  private togglePromptExpanded(): void {
    const nextExpanded: boolean = !this.isPromptExpanded;
    if (!nextExpanded) {
      this.onBeforeCollapse();
    }
    this.setPromptExpanded(nextExpanded);
    this.store.triggerHapticPreset('selection');
  }

  private badgeDisplaySymbol(kind: string, label: string): OrbitSymbolSource {
    if (kind === 'image') {
      return $r('sys.symbol.picture');
    }
    if (kind === 'skill') {
      return $r('sys.symbol.wand_and_stars');
    }
    if (kind === 'command' || kind === 'terminal') {
      return OrbitGlyph.TERMINAL_SQUARE;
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
    if (kind === 'staged') {
      return OrbitGlyph.GIT_COMPARE;
    }
    if (kind === 'diff' || kind === 'git_diff') {
      return label.toLowerCase().includes('staged')
        ? OrbitGlyph.GIT_COMPARE
        : OrbitGlyph.FILE_DIFF;
    }
    if (kind === 'pdf') {
      return $r('sys.symbol.doc_text');
    }
    if (kind === 'video') {
      return OrbitGlyph.FILM;
    }
    if (kind === 'audio') {
      return OrbitGlyph.MUSIC;
    }
    if (kind === 'quote') {
      return $r('sys.symbol.quote');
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
    if (badge.kind === 'quote') {
      // Reply quotes (e.g. `label: "Reply #3: ..."`, `path: null`) have no backing file.
      return nonBlankPath(badge.path).length > 0;
    }
    if (
      badge.kind !== 'file' &&
      badge.kind !== 'video' &&
      badge.kind !== 'audio' &&
      badge.kind !== 'pdf'
    ) {
      return false;
    }
    const byPath: string = nonBlankPath(badge.path);
    const target: string = byPath.length > 0 ? byPath : nonBlankPath(badge.label);
    return target.length > 0;
  }

  private openAttachmentBadge(badge: PromptBadgeDto): void {
    const byPath: string = nonBlankPath(badge.path);
    const target: string = badge.kind === 'quote'
      ? byPath
      : (byPath.length > 0 ? byPath : nonBlankPath(badge.label));
    if (target.length === 0) {
      return;
    }
    const cleanTarget: string = target.startsWith('@') ? target.substring(1).trim() : target;
    if (cleanTarget.length === 0) {
      return;
    }
    const parsed = parseStageLinkTarget(cleanTarget);
    const filePath: string = (parsed !== null && parsed.kind === 'file' && parsed.rawPath.length > 0)
      ? parsed.rawPath
      : cleanTarget;
    const focusLine: number | null = (parsed !== null && parsed.kind === 'file')
      ? parsed.startLine
      : null;
    const focusEndLine: number | null = (parsed !== null && parsed.kind === 'file')
      ? parsed.endLine
      : null;
    const effHost: string = this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
    const effCwd: string = resolveScopedCwd(effHost, this.cwd, this.store.selectedHostId, this.store.activeCwd);
    if (effHost.length > 0) {
      this.store.openSidePanelFileTab(
        effHost,
        effCwd.length > 0 ? effCwd : '~',
        filePath,
        focusLine,
        focusEndLine
      );
    }
  }

  private countTurnsDiscardedByRewind(targetSeq: number): number {
    const turns = this.store.stageTurns;
    let count: number = 0;
    for (let i = 0; i < turns.length; i++) {
      const turn = turns[i];
      const turnSeq: number = turn.userPrompt !== null ? turn.userPrompt.seq : turn.anchorSeq;
      if (turnSeq >= targetSeq && turnSeq > 0) {
        count += 1;
      }
    }
    return count;
  }

  private runRewindAction(
    seq: number,
    expectedHostId: string,
    expectedAgentId: string,
    restoreFiles: boolean
  ): void {
    if (
      this.store.rewindInFlight ||
      this.store.selectedHostId.trim() !== expectedHostId ||
      this.store.selectedAgentId.trim() !== expectedAgentId
    ) {
      return;
    }
    void this.store.rewindAgent(seq, restoreFiles).catch((_err: Object): void => {
      this.store.showToastResource($r('app.string.stage_rewind_failed'), true);
    });
  }

  private async confirmRewindToPrompt(): Promise<void> {
    if (this.promptSeq <= 0 || this.isUndoDisabled) {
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

    this.rewindDialogSeq += 1;
    const reqToken: number = this.rewindDialogSeq;
    this.rewindPreviewBusy = true;
    let preview: RewindPreviewDto | null = null;
    try {
      preview = await this.store.previewRewindAgent(seq);
    } catch (_err) {
      preview = null;
    } finally {
      if (reqToken === this.rewindDialogSeq) {
        this.rewindPreviewBusy = false;
      }
    }

    if (
      this.disposed ||
      reqToken !== this.rewindDialogSeq ||
      this.store.rewindInFlight ||
      this.store.selectedHostId.trim() !== expectedHostId ||
      this.store.selectedAgentId.trim() !== expectedAgentId
    ) {
      return;
    }

    const discardedTurns: number = this.countTurnsDiscardedByRewind(seq);
    const dialogMessage: Resource = discardedTurns > 0
      ? $r('app.string.stage_rewind_preview_turns', discardedTurns)
      : $r('app.string.stage_rewind_message');

    // When preview succeeds and reports `checkpoint_kind === 'none'` (or empty), gate out file restore.
    // When preview RPC is unavailable (`null`), preserve file-restore option as safe fallback.
    const checkpointKind: string = preview !== null
      ? (preview.checkpoint_kind ?? '').trim().toLowerCase()
      : '';
    const canRestoreFiles: boolean = preview === null || (checkpointKind.length > 0 && checkpointKind !== 'none');

    // Vertical order `[Undo messages, (Undo & restore files), Cancel]` keeps Cancel in the
    // bottom slot rather than placing the destructive red action where users expect Cancel.
    const buttons: AlertDialogButtonOptions[] = [
      {
        value: $r('app.string.stage_rewind_messages_only'),
        fontColor: ORBIT_COLOR.fgPrimary,
        action: (): void => {
          this.runRewindAction(seq, expectedHostId, expectedAgentId, false);
        }
      }
    ];
    if (canRestoreFiles) {
      buttons.push({
        value: $r('app.string.stage_rewind_restore_files'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.runRewindAction(seq, expectedHostId, expectedAgentId, true);
        }
      });
    }
    buttons.push({
      value: $r('app.string.action_cancel'),
      fontColor: ORBIT_COLOR.fgSecondary,
      action: (): void => {}
    });

    this.getUIContext().showAlertDialog({
      title: $r('app.string.stage_rewind_title'),
      message: dialogMessage,
      autoCancel: true,
      alignment: DialogAlignment.Center,
      buttonDirection: DialogButtonDirection.VERTICAL,
      buttons: buttons
    });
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
  private renderPromptBodyOverlay() {
    if (this.isLongPrompt) {
      Stack({ alignContent: Alignment.BottomStart }) {
        Column()
          .width('100%')
          .height(PROMPT_BODY_FADE_VEIL_HEIGHT_VP)
          .hitTestBehavior(HitTestMode.None)
          .linearGradient({
            direction: GradientDirection.Bottom,
            colors: PROMPT_BODY_FADE_VEIL_COLORS
          })
          .opacity(this.isPromptExpanded ? 0 : 1)
          .animation(
            OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
          )

        // Only collapsed long prompts accept body-surface tap to expand; when expanded this
        // overlay unmounts and the container drops to `HitTestMode.None` so native
        // `CopyOptions.LocalDevice` text selection has zero competition.
        if (!this.isPromptExpanded) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(Color.Transparent)
            .accessibilityText($r('app.string.stage_show_more'))
            .onClick((): void => {
              guardClickAgainstDrawerSwipe((): void => {
                this.togglePromptExpanded();
              });
            }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
        }
      }
      .width('100%')
      .height('100%')
      .hitTestBehavior(this.isPromptExpanded ? HitTestMode.None : HitTestMode.Default)
    }
  }

  @Builder
  private renderAttachmentBadge(badge: PromptBadgeDto, wrapped: boolean) {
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
      .responseRegion(wrapped ? WRAPPED_PILL_HIT_REGION : COMPACT_PILL_HIT_REGION)
      .alignItems(VerticalAlign.Center)
      .onClick((): void => {
        guardClickAgainstDrawerSwipe((): void => {
          this.openAttachmentBadge(badge);
        });
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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
  private renderSourceChipContent() {
    OrbitIcon({
      icon: this.isDeliveryFailure
        ? $r('sys.symbol.exclamationmark_triangle')
        : $r('sys.symbol.line_message'),
      iconSize: 11,
      iconColor: this.isDeliveryFailure ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.fgMuted
    })
      .flexShrink(0)
      .accessibilityLevel('no')

    Text(this.delegatedSourceLabel)
      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
      .lineHeight(OrbitTokens.LINE_HEIGHT_META)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .flexShrink(1)

    if (this.canNavigateToSource) {
      OrbitIcon({
        icon: $r('sys.symbol.arrow_up_right'),
        iconSize: 10,
        iconColor: ORBIT_COLOR.fgMuted
      })
        .opacity(0.75)
        .flexShrink(0)
        .accessibilityLevel('no')
    }
  }

  @Builder
  private renderBubbleInner() {
    // Non-image context & attachment badges inside the top of the bubble (Desktop parity)
    if (this.separated.attachmentBadges.length === 1) {
      this.renderAttachmentBadge(this.separated.attachmentBadges[0], false)
    } else if (this.separated.attachmentBadges.length > 1) {
      Flex({
        wrap: FlexWrap.Wrap,
        alignItems: ItemAlign.Center,
        space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) }
      }) {
        ForEach(
          this.separated.attachmentBadges,
          (badge: PromptBadgeDto, _idx: number): void => {
            this.renderAttachmentBadge(badge, true)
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
      Text(this.trimmedBody, { controller: this.bodyTextController })
        .attributeModifier(orbitTextBody(ORBIT_COLOR.fgPrimary))
        .lineHeight(OrbitTokens.LINE_HEIGHT_BUBBLE)
        .letterSpacing(0.1)
        .wordBreak(WordBreak.BREAK_WORD)
        .copyOption(CopyOptions.LocalDevice)
        .textAlign(TextAlign.Start)
        .maxLines(
          this.isLongPrompt && !this.isPromptExpanded
            ? PROMPT_COLLAPSED_MAX_LINES
            : PROMPT_EXPANDED_MAX_LINES
        )
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .overlay(this.renderPromptBodyOverlay(), { align: Alignment.BottomStart })
        .onAreaChange((_oldArea: Area, newArea: Area): void => {
          this.updateBodyOverflow(newArea);
        })

      if (this.isLongPrompt) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Text(
            this.isPromptExpanded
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
          guardClickAgainstDrawerSwipe((): void => {
            this.togglePromptExpanded();
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
    }
  }

  build() {
    if (this.hasAnyVisibleContent) {
      Column({ space: 0 }) {
        // Quiet right-aligned provenance label outside, above the top-right corner of delegated bubbles
        if (this.hasDelegatedSourceHeader || this.deliveryStatusResource !== null) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            if (this.hasDelegatedSourceHeader) {
              if (this.canNavigateToSource) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  this.renderSourceChipContent()
                }
                .padding({
                  left: OrbitTokens.SPACE_XS,
                  right: OrbitTokens.SPACE_XS,
                  top: 2,
                  bottom: 2
                })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .attributeModifier(TRANSPARENT_PRESS_BG_MOD)
                .hoverEffect(HoverEffect.Highlight)
                .responseRegion(SOURCE_LABEL_HIT_REGION)
                .alignItems(VerticalAlign.Center)
                .flexShrink(1)
                .accessibilityGroup(true)
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .accessibilityText(this.delegatedSourceLabel)
                .accessibilityDescription($r('app.string.action_open'))
                .onClick((): void => {
                  guardClickAgainstDrawerSwipe((): void => {
                    this.navigateToSourceAgent();
                  });
                }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
              } else {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  this.renderSourceChipContent()
                }
                .padding({
                  left: OrbitTokens.SPACE_XS,
                  right: OrbitTokens.SPACE_XS,
                  top: 2,
                  bottom: 2
                })
                .alignItems(VerticalAlign.Center)
                .flexShrink(1)
              }
            }

            if (this.deliveryStatusResource !== null) {
              Text(this.deliveryStatusResource)
                .attributeModifier(
                  orbitTextMeta(
                    this.isDeliveryFailure ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.statusWarning,
                    FontWeight.Medium
                  )
                )
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .maxLines(1)
                .flexShrink(0)
            }
          }
          .constraintSize({ maxWidth: '86%' })
          .clip(true)
          .padding({
            right: this.deliveryStatusResource !== null ? OrbitTokens.SPACE_SM : OrbitTokens.SPACE_XS
          })
          .margin({ bottom: OrbitTokens.SPACE_XS })
          .justifyContent(FlexAlign.End)
          .alignItems(VerticalAlign.Center)
        }

        // Right-aligned 56x56vp rounded-12 image thumbnails cleanly ABOVE the bubble (Desktop parity)
        if (this.separated.imageBadges.length >= PROMPT_IMAGE_HORIZONTAL_THRESHOLD) {
          Stack({ alignContent: Alignment.BottomEnd }) {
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
            .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(16) })
            .constraintSize({ maxWidth: '100%' })
            .onTouch((event: TouchEvent): void => {
              handleOrbitHorizontalScrollTouch(event, this.imageStripScroller);
            })
            .onWillScroll(
              (
                xOffset: number,
                _yOffset: number,
                scrollState: ScrollState,
                scrollSource: ScrollSource
              ): OffsetResult | void => {
                return handleOrbitHorizontalWillScroll(
                  xOffset,
                  scrollState,
                  scrollSource,
                  this.imageStripScroller
                );
              }
            )
            .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
              handleOrbitHorizontalDidScroll(xOffset, scrollState);
              this.syncImageStripAtEnd();
            })

            if (this.imageStripOverflowCount > 0 && !this.imageStripAtEnd) {
              Text(`+${this.imageStripOverflowCount}`)
                .fontSize(10)
                .fontWeight(FontWeight.Medium)
                .fontColor(ORBIT_COLOR.fgPrimary)
                .fontFeature('"tnum" 1')
                .minFontScale(1)
                .maxFontScale(1)
                .padding({
                  left: 5,
                  right: 5,
                  top: 1,
                  bottom: 1
                })
                .margin({ right: 4, bottom: 4 })
                .backgroundColor(ORBIT_COLOR.userBubble)
                .borderRadius(999)
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                .hitTestBehavior(HitTestMode.None)
            }
          }
          .constraintSize({ maxWidth: '86%' })
          .margin({ bottom: this.hasBubbleContent ? 6 : 0 })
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
          .attributeModifier(OrbitTheme.raisedCard(ORBIT_COLOR))
          .constraintSize({ maxWidth: '86%' })
          .alignItems(HorizontalAlign.Start)
          .clip(true)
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
              .enabled(!this.isUndoDisabled)
              .opacity(this.isUndoDisabled ? 0.45 : 1)
              .accessibilityText($r('app.string.stage_undo_to_here'))
              .onClick((): void => {
                guardClickAgainstDrawerSwipe((): void => {
                  if (this.isUndoDisabled) {
                    return;
                  }
                  this.store.triggerHapticPreset('selection');
                  void this.confirmRewindToPrompt();
                });
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
            }
          }
          .padding({ top: 6, bottom: 6, right: OrbitTokens.SPACE_SM })
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.End)
    }
  }
}
