import { webview } from '@kit.ArkWeb';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  openExternalLinkSmart,
  openExternalWebUrl
} from '../../model/OrbitDeviceBridge';
import {
  OrbitTokens,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow
} from '../common/OrbitCommonControls';
import {
  classifyExternalLink,
  extractDisplayHost
} from '../stage/OrbitExternalLinkLogic';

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

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private currentUrl: string = '';
  @Local private pageTitle: string = '';
  @Local private loadProgress: number = 0;
  @Local private canGoBack: boolean = false;
  @Local private canGoForward: boolean = false;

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
    this.store.shellStore.setExternalBrowserBackHandler(this.capturedPresentationId, this.backHandler);
    try {
      webview.WebviewController.initializeWebEngine();
    } catch (_err) {
      // Safe no-op if ArkWeb engine is already initialized or unavailable pre-attach.
    }
    this.applyCookiePreferences();
  }

  aboutToDisappear(): void {
    const id = this.capturedPresentationId > 0 ? this.capturedPresentationId : this.presentationId;
    this.store.shellStore.clearExternalBrowserBackHandler(id, this.backHandler);
    this.flushCookiesQuietly();
    if (id > 0) {
      this.onNativeDisappear(id);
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
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? OrbitTokens.MENU_ICON_SIZE
    })
  }

  @Builder
  private renderOverflowMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_arrow_up_right'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.browser_open_in_system')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            openExternalWebUrl(this.getUIContext().getHostContext(), this.activeUrl());
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_copy'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.browser_copy_link')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.copyToClipboard(this.activeUrl(), $r('app.string.stage_copied_link'));
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  build() {
    Column({ space: 0 }) {
      // Top browser chrome bar
      Row({ space: OrbitTokens.SPACE_XS }) {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_x'),
            iconSize: 16,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.action_close'))
        .onClick(() => {
          this.flushCookiesQuietly();
          const id = this.capturedPresentationId > 0 ? this.capturedPresentationId : this.presentationId;
          this.onClose(id);
        })

        Column({ space: 1 }) {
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

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_chevron_left'),
            iconSize: 16,
            iconColor: this.canGoBack
              ? this.store.palette.iconPrimary
              : this.store.palette.fgFaint
          })
        }
        .width(OrbitTokens.CONTROL_SM)
        .height(OrbitTokens.CONTROL_SM)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .enabled(this.canGoBack)
        .accessibilityText($r('app.string.browser_back_a11y'))
        .onClick(() => {
          try {
            if (this.webCtrl.accessBackward()) {
              this.webCtrl.backward();
            }
          } catch (_err) {
            // Ignore transient navigation errors.
          }
        })

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_chevron_right'),
            iconSize: 16,
            iconColor: this.canGoForward
              ? this.store.palette.iconPrimary
              : this.store.palette.fgFaint
          })
        }
        .width(OrbitTokens.CONTROL_SM)
        .height(OrbitTokens.CONTROL_SM)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .enabled(this.canGoForward)
        .accessibilityText($r('app.string.browser_forward_a11y'))
        .onClick(() => {
          try {
            if (this.webCtrl.accessForward()) {
              this.webCtrl.forward();
            }
          } catch (_err) {
            // Ignore transient navigation errors.
          }
        })

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 14,
            iconColor: this.store.palette.iconSecondary
          })
        }
        .width(OrbitTokens.CONTROL_SM)
        .height(OrbitTokens.CONTROL_SM)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.browser_reload_a11y'))
        .onClick(() => {
          try {
            this.webCtrl.refresh();
          } catch (_err) {
            // Ignore transient reload errors.
          }
        })

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_ellipsis'),
            iconSize: 16,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.CONTROL_SM)
        .height(OrbitTokens.CONTROL_SM)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.browser_more_a11y'))
        .bindMenu(this.renderOverflowMenu())
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD + this.store.safeLeftVp,
        right: OrbitTokens.SPACE_MD + this.store.safeRightVp,
        top: OrbitTokens.SPACE_SM + this.store.safeTopVp,
        bottom: OrbitTokens.SPACE_SM
      })
      .backgroundColor(this.store.palette.drawer)
      .border({
        width: { bottom: OrbitTokens.HAIRLINE },
        color: this.store.palette.hairline
      })
      .alignItems(VerticalAlign.Center)

      if (this.loadProgress > 0 && this.loadProgress < 100) {
        Progress({ value: this.loadProgress, total: 100, type: ProgressType.Linear })
          .width('100%')
          .height(2)
          .color(this.store.palette.accentPrimary)
          .backgroundColor(Color.Transparent)
      }

      if (this.initialUrl.trim().length > 0) {
        Web({ src: this.initialUrl.trim(), controller: this.webCtrl })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .databaseAccess(true)
          .fileAccess(false)
          .geolocationAccess(false)
          .zoomAccess(true)
          .darkMode(WebDarkMode.Auto)
          .layoutWeight(1)
          .width('100%')
          .backgroundColor(this.store.palette.canvas)
          .onControllerAttached(() => {
            this.applyCookiePreferences();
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
    }
    .width('100%')
    .height('100%')
    .padding({ bottom: this.store.safeBottomVp })
    .backgroundColor(this.store.palette.canvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
