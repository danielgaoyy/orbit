import { common } from '@kit.AbilityKit';
import { LengthMetrics, MeasureOptions, UIContext } from '@kit.ArkUI';
import {
  HighlightedLineDto,
  HighlightedTokenDto,
  InlineSpanDto,
  RichBlockDto,
  inferMediaModalityFromPath,
  resolveScopedCwd
} from '../../model/OrbitTypes';
import {
  OrbitInlineSpanModel,
  OrbitRichBlockModel,
  OrbitTableRowModel,
  RenderedQuoteRangeMapping,
  deriveRichBlockKey,
  extractQuotedSourceText,
  resolveInlineMathCapsulePiece
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { openExternalLinkSmart } from '../../model/OrbitDeviceBridge';
import { parseStageLinkTarget, resolveStageFileLinkPath } from './StageLinkLogic';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { OrbitCopyIconButton, OrbitIcon } from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe,
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import { DiagramBlockView } from './DiagramBlockView';
import { OrbitDecodedOvdl } from '../../model/OrbitBinaryStageDecoder';
import { OrbitOvdlCanvasView } from './OrbitOvdlCanvasView';
import {
  InlineDefaultColorKind,
  buildOrGetCodeStyledString,
  buildOrGetInlineStyledString,
  computeCodeContentFingerprint,
  stripInlineCodePadding
} from './OrbitStyledTextCache';

import {
  dispatchCachedMathLightbox,
  recordStageHostContext
} from './RichMarkdownTableLayout';

@ComponentV2
export struct OrbitMathBlockCard {
  @Param @Require block: OrbitRichBlockModel;
  @Param inSheet: boolean = false;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly mathHScroller: Scroller = new Scroller();
  private lastBlockKey: string = '';
  private mathReqSeq: number = 0;
  @Local private mathOvdl: OrbitDecodedOvdl | null = null;

  @Computed
  get rawLatexSource(): string {
    return this.block.mathTex.length > 0 ? this.block.mathTex : this.block.plainText;
  }

  private refreshMathOvdl(): void {
    const tex = this.rawLatexSource.trim();
    if (tex.length === 0) {
      this.mathOvdl = null;
      return;
    }
    const isDark = this.store.palette.isDark;
    const cacheKey = `math|b|${isDark ? 'd' : 'l'}|${tex}`;
    const cached = this.store.getCachedOvdl(cacheKey);
    if (cached !== null) {
      this.mathOvdl = cached;
      return;
    }
    this.mathOvdl = null;
    this.mathReqSeq += 1;
    const seq = this.mathReqSeq;
    setTimeout((): void => {
      if (seq !== this.mathReqSeq) {
        return;
      }
      const compiled = this.store.compileMathOvdlSync(tex, true, isDark);
      if (seq === this.mathReqSeq) {
        this.mathOvdl = compiled;
      }
    }, 0);
  }

  private openFormulaLightbox(): void {
    this.store.openMathLightbox(
      this.rawLatexSource,
      this.block.mathMl,
      this.store.palette.isDark
    );
  }

  aboutToAppear(): void {
    this.lastBlockKey = this.block.blockKey;
    this.refreshMathOvdl();
  }

  aboutToRecycle(): void {
    this.mathReqSeq += 1;
  }

  aboutToReuse(): void {
    const nextKey = this.block.blockKey;
    if (nextKey !== this.lastBlockKey) {
      this.lastBlockKey = nextKey;
      try {
        this.mathHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
      } catch (_err) {
        // Ignore when scroller is detached during recycle.
      }
    }
    this.refreshMathOvdl();
  }

  @Monitor('block', 'store.palette')
  onMathBlockChanged(_mon: IMonitor): void {
    const nextKey = this.block.blockKey;
    if (nextKey !== this.lastBlockKey) {
      this.lastBlockKey = nextKey;
      try {
        this.mathHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
      } catch (_err) {
        // Ignore when scroller is detached during recycle.
      }
    }
    this.refreshMathOvdl();
  }

  build() {
    if (this.mathOvdl !== null || this.block.mathUnicode.length > 0) {
      Column() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.math_block_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          Blank()
          if (this.rawLatexSource.length > 0) {
            OrbitCopyIconButton({
              content: this.rawLatexSource,
              accessibilityLabel: $r('app.string.action_copy'),
              buttonSize: OrbitTokens.HIT_COMPACT
            })
          }
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 4 }) {
              Text($r('app.string.action_expand'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
                .fontSize(12)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.accentPrimary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .backgroundColor(ORBIT_COLOR.subtleSurface)
          .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
          .onClick((): void => {
            guardClickAgainstDrawerSwipe((): void => {
              this.openFormulaLightbox();
            });
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
        }
        .width('100%')
        .constraintSize({ minHeight: 44 })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_XS,
          top: OrbitTokens.SPACE_MICRO,
          bottom: OrbitTokens.SPACE_MICRO
        })
        .alignItems(VerticalAlign.Center)
        .border({
          width: { bottom: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })

        Scroll(this.mathHScroller) {
          if (this.mathOvdl !== null) {
            Row() {
              Column() {
                OrbitOvdlCanvasView({ displayList: this.mathOvdl })
              }
              .width(Math.min(2400, Math.max(64, this.mathOvdl.widthPt)))
              .height(Math.min(640, Math.max(28, this.mathOvdl.heightPt)))
            }
            .padding(OrbitTokens.SPACE_MD)
          } else {
            Text(this.block.mathUnicode)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
              .fontFeature('"tnum" 1')
              .lineHeight(`${OrbitTokens.LINE_HEIGHT_CODE}fp`)
              .padding(OrbitTokens.SPACE_MD)
              .copyOption(CopyOptions.LocalDevice)
          }
        }
        .align(Alignment.TopStart)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
        .onTouch((event: TouchEvent): void => {
          if (!this.inSheet) {
            handleOrbitHorizontalScrollTouch(event, this.mathHScroller);
          }
        })
        .onWillScroll(
          (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
            if (!this.inSheet) {
              return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.mathHScroller);
            }
          }
        )
        .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
          if (!this.inSheet) {
            handleOrbitHorizontalDidScroll(xOffset, scrollState);
          }
        })
        .width('100%')
      }
      .width('100%')
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .clip(true)
      .alignItems(HorizontalAlign.Start)
    } else {
      Row({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Text($r('app.string.math_block_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Bold))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .backgroundColor(ORBIT_COLOR.accentPrimarySoft)
            .borderRadius(999)

          Text(
            this.block.mathTex.length > 0
              ? this.block.mathTex
              : $r('app.string.math_complex_formula')
          )
            .fontSize(OrbitTokens.FONT_META)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontWeight(FontWeight.Normal)
            .fontColor(ORBIT_COLOR.fgSecondary)
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .alignItems(VerticalAlign.Center)
        .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            this.openFormulaLightbox();
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

        if (this.rawLatexSource.length > 0) {
          OrbitCopyIconButton({
            content: this.rawLatexSource,
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.accentPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            this.openFormulaLightbox();
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .alignItems(VerticalAlign.Center)
    }
  }
}

function appendLoopbackMediaQuery(url: string, query: string): string {
  if (!/^http:\/\/127\.0\.0\.1:\d+\/m\//i.test(url)) {
    return url;
  }
  const sep = url.includes('?') ? '&' : '?';
  return `${url}${sep}${query}`;
}

@ComponentV2
export struct OrbitInlineMediaCard {
  @Param @Require block: OrbitRichBlockModel;
  @Param hostId: string = '';
  @Param cwd: string = '';

  @Local private resolvedUri: string = '';
  @Local private previewFallback: boolean = false;
  @Local private imageFailed: boolean = false;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.resolveMediaSource();
  }

  aboutToReuse(): void {
    this.resolveMediaSource();
  }

  @Monitor('block.mediaUrl', 'hostId', 'cwd')
  onMediaInputsChanged(_mon: IMonitor): void {
    this.resolveMediaSource();
  }

  private effectiveHostId(): string {
    const clean = this.hostId.trim();
    return clean.length > 0 ? clean : this.store.selectedHostId.trim();
  }

  private effectiveCwd(): string {
    return resolveScopedCwd(this.effectiveHostId(), this.cwd, this.store.selectedHostId, this.store.activeCwd);
  }

  private normalizedKind(): 'image' | 'video' | 'audio' | 'pdf' {
    const k = this.block.mediaKind.trim().toLowerCase();
    if (k === 'video' || k === 'audio' || k === 'pdf') {
      return k;
    }
    const inferred = inferMediaModalityFromPath(this.block.mediaUrl);
    if (inferred === 'image' || inferred === 'video' || inferred === 'audio' || inferred === 'pdf') {
      return inferred;
    }
    return 'image';
  }

  private displayTitle(): string {
    const cleanAlt = this.block.mediaAlt.trim();
    if (cleanAlt.length > 0) {
      return cleanAlt;
    }
    const raw = this.block.mediaUrl.trim();
    const slash = raw.lastIndexOf('/');
    return slash >= 0 && slash < raw.length - 1 ? raw.substring(slash + 1) : raw;
  }

  private resolveMediaSource(): void {
    this.imageFailed = false;
    this.previewFallback = false;
    const raw = this.block.mediaUrl.trim();
    if (raw.length === 0) {
      this.resolvedUri = '';
      return;
    }
    const lower = raw.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://') || lower.startsWith('data:')) {
      this.resolvedUri = raw;
      return;
    }
    const resolved = this.store.resolveMediaUrl(this.effectiveHostId(), this.effectiveCwd(), raw);
    this.resolvedUri = resolved !== null ? resolved.url : '';
  }

  private inlineImageUri(): string {
    if (this.resolvedUri.length === 0 || this.previewFallback) {
      return this.resolvedUri;
    }
    return appendLoopbackMediaQuery(this.resolvedUri, 'preview=1&w=1280&q=82');
  }

  private streamVideoUri(): string {
    if (this.resolvedUri.length === 0) {
      return '';
    }
    return appendLoopbackMediaQuery(this.resolvedUri, 'stream=preview');
  }

  build() {
    Column({ space: 4 }) {
      if (this.normalizedKind() === 'image') {
        if (this.resolvedUri.length > 0 && !this.imageFailed) {
          Image(this.inlineImageUri())
            .width('100%')
            .constraintSize({ maxHeight: 300 })
            .objectFit(ImageFit.Contain)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .backgroundColor(ORBIT_COLOR.code)
            .onError(() => {
              if (!this.previewFallback && this.inlineImageUri() !== this.resolvedUri) {
                this.previewFallback = true;
              } else {
                this.imageFailed = true;
              }
            })
            .onClick(() => {
              this.store.openImageViewerModal(this.resolvedUri, this.displayTitle());
            })
        } else {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: $r('sys.symbol.picture'),
              iconSize: 16,
              iconColor: ORBIT_COLOR.fgSecondary
            })
            Column({ space: 2 }) {
              Text(this.displayTitle())
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text($r('app.string.media_tap_preview'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxLines(1)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_SM)
          .backgroundColor(ORBIT_COLOR.code)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .onClick(() => {
            if (this.resolvedUri.length > 0) {
              this.store.openImageViewerModal(this.resolvedUri, this.displayTitle());
            } else {
              this.store.openSidePanelFileTab(this.effectiveHostId(), this.effectiveCwd(), this.block.mediaUrl);
            }
          })
        }
        if (this.block.mediaAlt.trim().length > 0) {
          Text(this.block.mediaAlt.trim())
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      } else {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Stack({ alignContent: Alignment.Center }) {
            OrbitIcon({
              icon: this.normalizedKind() === 'video'
                ? $r('sys.symbol.play')
                : (this.normalizedKind() === 'audio'
                  ? OrbitGlyph.MUSIC
                  : $r('sys.symbol.doc_text')),
              iconSize: 16,
              iconColor: this.normalizedKind() === 'video' ? ORBIT_COLOR.terminalFg : ORBIT_COLOR.fgSecondary
            })
          }
          .width(this.normalizedKind() === 'video' ? 48 : 34)
          .height(36)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .backgroundColor(this.normalizedKind() === 'video' ? ORBIT_COLOR.overlayPillBg : ORBIT_COLOR.elevated)

          Column({ space: 2 }) {
            Text(this.displayTitle())
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(
              this.normalizedKind() === 'video'
                ? $r('app.string.media_tap_play_video')
                : (this.normalizedKind() === 'audio'
                  ? $r('app.string.media_tap_play_audio')
                  : $r('app.string.media_tap_view_pdf'))
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          OrbitIcon({
            icon: $r('sys.symbol.chevron_right'),
            iconSize: 14,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_SM)
        .backgroundColor(ORBIT_COLOR.code)
        .borderRadius(OrbitTokens.RADIUS_MD)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .onClick(() => {
          const kind = this.normalizedKind();
          if ((kind === 'video' || kind === 'audio') && this.resolvedUri.length > 0) {
            const mediaUri = kind === 'video' ? this.streamVideoUri() : this.resolvedUri;
            this.store.openMediaViewerModal(mediaUri, this.displayTitle(), kind);
          } else {
            this.store.openSidePanelFileTab(this.effectiveHostId(), this.effectiveCwd(), this.block.mediaUrl, null, null, true);
          }
        })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/**
 * Pure core-driven rich Markdown renderer used by modal sheets, agent cards, and subagent views.
 * Main `StreamStage` flattens blocks directly into virtualized `ListItem` rows while sharing
 * the exact same `OrbitPlainQuotableText`, `OrbitQuotableSpanText`, `CodeHighlightBox`,
 * `MarkdownTableBox`, `OrbitMathBlockCard`, and `DiagramBlockView` primitives.
 */
