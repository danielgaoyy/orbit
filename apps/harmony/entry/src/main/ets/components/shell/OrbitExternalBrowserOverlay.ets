import { LengthMetrics } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  openExternalLinkSmart,
  openExternalWebUrl
} from '../../model/OrbitDeviceBridge';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitTokens,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitNativeMenuOptions,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitHeaderIconButton,
  OrbitMenuActionParams,
  OrbitMenuActionRow
} from '../common/OrbitCommonControls';
import {
  classifyExternalLink,
  extractDisplayHost
} from '../stage/OrbitExternalLinkLogic';

const BROWSER_BOTTOM_BUTTON_SIZE: number = 44;

/**
 * Full-screen persistent-cookie in-app browser hosted in its own `bindContentCover` slot on
 * `AdaptiveWorkspace` (independent of `OrbitShellStore.modalRoute` so opening an external link
 * from Shared Board, Side Questions, File Explorer, or Dev Scripts NEVER dismisses the sheet
 * underneath). Completely separated from `OrbitWebviewHost` (which stays `javaScriptAccess(false)`
 * strictly for offline diagram/formula rendering).
 */
@ComponentV2
export struct OrbitExternalBrowserOverlay {
  @Param initialUrl: string = '';
  @Param presentationId: number = 0;
  @Event onClose: (presentationId: number) => void = (_id: number) => {};
  @Event onNativeDisappear: (presentationId: number) => void = (_id: number) => {};

  @Local private currentUrl: string = '';
  @Local private pageTitle: string = '';
  @Local private loadProgress: number = 0;
  @Local private canGoBack: boolean = false;
  @Local private canGoForward: boolean = false;
  @Local private isOverflowMenuOpen: boolean = false;
  @Local private loadErrorDesc: string = '';

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private capturedPresentationId: number = 0;
  private readonly webCtrl: webview.WebviewController = new webview.WebviewController();
  private readonly backHandler: () => boolean = (): boolean => {
    return this.handleHardwareBack();
  };

  private applyCookiePreferences(): void {
    try {
      webview.WebCookieManager.putAcceptCookieEnabled(true);
      webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true);
    } catch (_err) {
      // Retried once ArkWeb finishes attaching the WebviewController.
    }
  }

  aboutToAppear(): void {
    this.capturedPresentationId = this.presentationId;
    this.currentUrl = this.initialUrl.trim();
    this.pageTitle = '';
    this.loadProgress = 0;
    this.loadErrorDesc = '';
    this.store.shellStore.setExternalBrowserBackHandler(this.capturedPresentationId, this.backHandler);
    try {
      webview.WebviewController.initializeWebEngine();
    } catch (_err) {
      // Safe no-op if ArkWeb engine is already initialized or unavailable pre-attach.
    }
    this.applyCookiePreferences();
  }

  aboutToDisappear(): void {
    this.isOverflowMenuOpen = false;
    const id = this.capturedPresentationId > 0 ? this.capturedPresentationId : this.presentationId;
    this.store.shellStore.clearExternalBrowserBackHandler(id, this.backHandler);
    this.flushCookiesQuietly();
    if (id > 0) {
      this.onNativeDisappear(id);
    }
  }

  @Computed
  get isCompactWidth(): boolean {
    return this.store.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN;
  }

  @Computed
  get isLoadingProgressVisible(): boolean {
    return this.loadProgress > 0 && this.loadProgress < 100;
  }

  private closeOverlay(): void {
    this.isOverflowMenuOpen = false;
    this.flushCookiesQuietly();
    const id = this.capturedPresentationId > 0 ? this.capturedPresentationId : this.presentationId;
    this.onClose(id);
  }

  private goBack(): void {
    try {
      if (this.webCtrl.accessBackward()) {
        this.webCtrl.backward();
      }
    } catch (_err) {
      // Ignore transient navigation errors.
    }
  }

  private goForward(): void {
    try {
      if (this.webCtrl.accessForward()) {
        this.webCtrl.forward();
      }
    } catch (_err) {
      // Ignore transient navigation errors.
    }
  }

  private reloadPage(): void {
    this.loadErrorDesc = '';
    try {
      this.webCtrl.refresh();
    } catch (_err) {
      // Ignore transient reload errors.
    }
  }

  private flushCookiesQuietly(): void {
    try {
      webview.WebCookieManager.saveCookieAsync().catch(() => {
        // Best-effort cookie flush to persistent storage.
      });
    } catch (_err) {
      // Best-effort cookie flush.
    }
  }

  private handleHardwareBack(): boolean {
    try {
      if (this.webCtrl.accessBackward()) {
        this.webCtrl.backward();
        this.syncNavButtons();
        return true;
      }
    } catch (_err) {
      // Fall through to dismiss overlay.
    }
    return false;
  }

  private syncNavButtons(): void {
    try {
      this.canGoBack = this.webCtrl.accessBackward();
      this.canGoForward = this.webCtrl.accessForward();
      const liveUrl = this.webCtrl.getUrl();
      if (liveUrl !== undefined && liveUrl !== null && liveUrl.trim().length > 0) {
        this.currentUrl = liveUrl.trim();
      }
    } catch (_err) {
      // Ignore transient WebView controller errors during mount/unmount.
    }
  }

  private activeUrl(): string {
    return this.currentUrl.length > 0 ? this.currentUrl : this.initialUrl.trim();
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      symbol: params.symbol,
      symbolWeight: params.symbolWeight ?? FontWeight.Normal,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ??
        (params.symbol !== undefined ? OrbitTokens.MENU_SYMBOL_SIZE : OrbitTokens.MENU_ICON_SIZE)
    })
  }

  @Builder
  private renderOverflowMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.arrow_right_up_and_square'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.browser_open_in_system')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick((): void => {
            this.isOverflowMenuOpen = false;
            openExternalWebUrl(this.getUIContext().getHostContext(), this.activeUrl());
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.doc_text_on_doc_text'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.browser_copy_link')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick((): void => {
            this.isOverflowMenuOpen = false;
            this.store.copyToClipboard(this.activeUrl(), $r('app.string.stage_copied_link'));
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  build() {
    Column({ space: 0 }) {
      // Top browser chrome bar
      Row({ space: OrbitTokens.HEADER_BUTTON_GAP }) {
        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.xmark'),
          iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
          iconWeight: FontWeight.Normal,
          iconColor: this.store.palette.iconPrimary,
          accessibilityLabel: $r('app.string.action_close'),
          buttonSize: OrbitTokens.HIT_COMPACT,
          showFallbackBorder: false,
          onAction: (): void => {
            this.closeOverlay();
          }
        })

        Column({ space: OrbitTokens.SPACE_MICRO }) {
          Text(
            this.pageTitle.trim().length > 0
              ? this.pageTitle.trim()
              : (this.loadProgress < 100
                ? $r('app.string.browser_loading_label')
                : extractDisplayHost(this.activeUrl()))
          )
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(extractDisplayHost(this.activeUrl()))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })

        if (!this.isCompactWidth) {
          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.chevron_backward'),
            iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
            iconWeight: FontWeight.Normal,
            iconColor: this.store.palette.iconPrimary,
            accessibilityLabel: $r('app.string.browser_back_a11y'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            showFallbackBorder: false,
            isEnabled: this.canGoBack,
            onAction: (): void => {
              this.goBack();
            }
          })

          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.chevron_forward'),
            iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
            iconWeight: FontWeight.Normal,
            iconColor: this.store.palette.iconPrimary,
            accessibilityLabel: $r('app.string.browser_forward_a11y'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            showFallbackBorder: false,
            isEnabled: this.canGoForward,
            onAction: (): void => {
              this.goForward();
            }
          })

          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.arrow_clockwise'),
            iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
            iconWeight: FontWeight.Normal,
            iconColor: this.store.palette.iconPrimary,
            accessibilityLabel: $r('app.string.browser_reload_a11y'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            showFallbackBorder: false,
            onAction: (): void => {
              this.reloadPage();
            }
          })
        }

        Column() {
          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.dot_grid_2x2'),
            iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
            iconWeight: FontWeight.Normal,
            iconColor: this.store.palette.iconPrimary,
            isActive: this.isOverflowMenuOpen,
            accessibilityLabel: $r('app.string.browser_more_a11y'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            showFallbackBorder: false,
            onAction: (): void => {
              this.isOverflowMenuOpen = !this.isOverflowMenuOpen;
            }
          })
        }
        .bindMenu(
          this.isOverflowMenuOpen,
          this.renderOverflowMenu(),
          orbitNativeMenuOptions(Placement.BottomRight, HapticFeedbackMode.AUTO, (): void => {
            this.isOverflowMenuOpen = false;
          })
        )
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD + this.store.safeLeftVp,
        right: OrbitTokens.SPACE_MD + this.store.safeRightVp,
        top: OrbitTokens.SPACE_SM + this.store.safeTopVp,
        bottom: OrbitTokens.SPACE_SM
      })
      .backgroundColor(this.store.palette.drawer)
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(this.store.palette.hairline)
        .width('100%')

      Stack({ alignContent: Alignment.Top }) {
        if (this.initialUrl.trim().length > 0) {
          Web({ src: this.initialUrl.trim(), controller: this.webCtrl })
            .javaScriptAccess(true)
            .domStorageAccess(true)
            .databaseAccess(true)
            .fileAccess(false)
            .geolocationAccess(false)
            .zoomAccess(true)
            .darkMode(WebDarkMode.Auto)
            .width('100%')
            .height('100%')
            .backgroundColor(this.store.palette.canvas)
            .onControllerAttached((): void => {
              this.applyCookiePreferences();
            })
            .onPageBegin((event): void => {
              this.loadErrorDesc = '';
              if (event !== undefined && event !== null && event.url.trim().length > 0) {
                this.currentUrl = event.url.trim();
              }
            })
            .onProgressChange((event) => {
              if (event !== undefined && event !== null) {
                this.loadProgress = event.newProgress;
              }
            })
            .onTitleReceive((event) => {
              if (event !== undefined && event !== null && event.title.trim().length > 0) {
                this.pageTitle = event.title.trim();
              }
            })
            .onRefreshAccessedHistory((): void => {
              this.syncNavButtons();
            })
            .onErrorReceive((event): void => {
              if (
                event !== undefined &&
                event !== null &&
                event.request !== undefined &&
                event.request !== null &&
                event.request.isMainFrame()
              ) {
                const desc = event.error !== undefined && event.error !== null
                  ? event.error.getErrorInfo().trim()
                  : '';
                this.loadErrorDesc = desc.length > 0 ? desc : extractDisplayHost(this.activeUrl());
                this.loadProgress = 100;
              }
            })
            .onPageEnd((event) => {
              if (event !== undefined && event !== null && event.url.trim().length > 0) {
                this.currentUrl = event.url.trim();
              }
              this.loadProgress = 100;
              this.syncNavButtons();
              this.flushCookiesQuietly();
            })
            .onLoadIntercept((event) => {
              if (event === undefined || event === null || event.data === undefined || event.data === null) {
                return false;
              }
              if (!event.data.isMainFrame()) {
                return false;
              }
              const reqUrl = event.data.getRequestUrl();
              if (reqUrl === undefined || reqUrl === null || reqUrl.trim().length === 0) {
                return false;
              }
              if (reqUrl.trim().toLowerCase() === 'about:blank') {
                return false;
              }
              const kind = classifyExternalLink(reqUrl);
              if (kind === 'blocked_or_invalid') {
                return true;
              }
              if (kind === 'non_web_scheme') {
                // Forward app deep-link schemes (e.g., SSO callback / native app handoff / mailto:) to OS.
                openExternalLinkSmart(
                  this.getUIContext().getHostContext(),
                  reqUrl,
                  undefined,
                  'system_browser'
                );
                return true;
              }
              return false;
            })
        }

        Progress({ value: this.loadProgress, total: 100, type: ProgressType.Linear })
          .width('100%')
          .height(2)
          .color(this.store.palette.accentPrimary)
          .backgroundColor(Color.Transparent)
          .style({
            strokeWidth: 2,
            enableSmoothEffect: !this.store.shellStore.reducedMotion
          })
          .opacity(this.isLoadingProgressVisible ? 1 : 0)
          .animation(
            OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.store.shellStore.reducedMotion)
          )
          .hitTestBehavior(HitTestMode.None)
          .accessibilityLevel('no')

        if (this.loadErrorDesc.length > 0) {
          Column({ space: OrbitTokens.SPACE_MD }) {
            SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
              .fontSize(32)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([this.store.palette.statusWarning])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .accessibilityLevel('no')

            Text(this.loadErrorDesc)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
              .textAlign(TextAlign.Center)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({ left: OrbitTokens.SPACE_XL, right: OrbitTokens.SPACE_XL })

            Flex({
              wrap: FlexWrap.Wrap,
              justifyContent: FlexAlign.Center,
              alignItems: ItemAlign.Center,
              space: {
                main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
                cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
              }
            }) {
              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Text($r('app.string.common_retry'))
                  .attributeModifier(orbitTextMeta(this.store.palette.onAccent, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
              .backgroundColor(this.store.palette.accentPrimaryFill)
              .onClick((): void => {
                this.reloadPage();
              })

              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Text($r('app.string.browser_open_in_system'))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
              .backgroundColor(this.store.palette.subtleSurface)
              .onClick((): void => {
                openExternalWebUrl(this.getUIContext().getHostContext(), this.activeUrl());
              })
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .backgroundColor(this.store.palette.canvas)
        }
      }
      .width('100%')
      .layoutWeight(1)

      if (this.isCompactWidth) {
        Column({ space: 0 }) {
          Divider()
            .strokeWidth(OrbitTokens.HAIRLINE)
            .color(this.store.palette.hairline)
            .width('100%')

          Row() {
            OrbitHeaderIconButton({
              symbol: $r('sys.symbol.chevron_backward'),
              iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
              iconWeight: FontWeight.Normal,
              iconColor: this.store.palette.iconPrimary,
              accessibilityLabel: $r('app.string.browser_back_a11y'),
              buttonSize: BROWSER_BOTTOM_BUTTON_SIZE,
              showFallbackBorder: false,
              isEnabled: this.canGoBack,
              onAction: (): void => {
                this.goBack();
              }
            })

            OrbitHeaderIconButton({
              symbol: $r('sys.symbol.chevron_forward'),
              iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
              iconWeight: FontWeight.Normal,
              iconColor: this.store.palette.iconPrimary,
              accessibilityLabel: $r('app.string.browser_forward_a11y'),
              buttonSize: BROWSER_BOTTOM_BUTTON_SIZE,
              showFallbackBorder: false,
              isEnabled: this.canGoForward,
              onAction: (): void => {
                this.goForward();
              }
            })

            OrbitHeaderIconButton({
              symbol: $r('sys.symbol.arrow_clockwise'),
              iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
              iconWeight: FontWeight.Normal,
              iconColor: this.store.palette.iconPrimary,
              accessibilityLabel: $r('app.string.browser_reload_a11y'),
              buttonSize: BROWSER_BOTTOM_BUTTON_SIZE,
              showFallbackBorder: false,
              onAction: (): void => {
                this.reloadPage();
              }
            })
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_MD + this.store.safeLeftVp,
            right: OrbitTokens.SPACE_MD + this.store.safeRightVp,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .justifyContent(FlexAlign.SpaceEvenly)
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .padding({ bottom: this.store.keyboardHeightVp > 0 ? 0 : this.store.safeBottomVp })
        .backgroundColor(this.store.palette.drawer)
      }

      if (this.store.keyboardHeightVp > 0) {
        Column()
          .width('100%')
          .height(this.store.keyboardHeightVp)
          .backgroundColor(this.store.palette.canvas)
      }
    }
    .width('100%')
    .height('100%')
    .padding({
      bottom: (this.isCompactWidth || this.store.keyboardHeightVp > 0) ? 0 : this.store.safeBottomVp
    })
    .backgroundColor(this.store.palette.canvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
