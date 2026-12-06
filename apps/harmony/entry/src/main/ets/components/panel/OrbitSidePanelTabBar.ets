import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { basenameOfPath } from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  OrbitSidePanelKind,
  OrbitSidePanelStore,
  OrbitSidePanelTab
} from '../../model/stores/OrbitSidePanelStore';
import {
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitTextMeta,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';
import {
  OrbitSubagentTabAvatar,
  isIndividualSubagentTab
} from './OrbitScopedAgentTabs';

export function isSidePanelKindSystemSymbol(kind: OrbitSidePanelKind): boolean {
  return kind !== 'terminal';
}

export function resolveSidePanelKindSymbol(kind: OrbitSidePanelKind): Resource {
  if (kind === 'review') {
    return $r('sys.symbol.difference');
  }
  if (kind === 'files') {
    return $r('sys.symbol.folder');
  }
  if (kind === 'file') {
    return $r('sys.symbol.code_square');
  }
  if (kind === 'terminal') {
    return $r('app.media.ic_lucide_square_terminal');
  }
  if (kind === 'board') {
    return $r('sys.symbol.doc_text');
  }
  if (kind === 'side_question') {
    return $r('sys.symbol.questionmark_circle');
  }
  if (kind === 'subagent') {
    return $r('sys.symbol.person_2');
  }
  if (kind === 'peer') {
    return $r('sys.symbol.rectangle_split_1x2');
  }
  return $r('sys.symbol.list_bullet_square');
}

export function resolveSidePanelKindTitleRes(kind: OrbitSidePanelKind): Resource | null {
  if (kind === 'review') {
    return $r('app.string.sidepanel_tile_review');
  }
  if (kind === 'files') {
    return $r('app.string.sidepanel_tile_files');
  }
  if (kind === 'terminal') {
    return $r('app.string.sidepanel_tile_terminal');
  }
  if (kind === 'board') {
    return $r('app.string.sidepanel_tile_board');
  }
  if (kind === 'side_question') {
    return $r('app.string.sidepanel_tile_side_question');
  }
  if (kind === 'briefing') {
    return $r('app.string.sidepanel_tile_briefing');
  }
  return null;
}

/**
 * Horizontal capsule tab strip + `+` Launchpad trigger + panel dismiss control.
 * Used identically across sm bottom Sheet and md/lg inline right panel.
 */
@ComponentV2
export struct OrbitSidePanelTabBar {
  @Param isCompactSheet: boolean = false;
  @Event onClosePanel: () => void = () => {};

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private sidePanelStore: OrbitSidePanelStore = orbitRuntime().sidePanelStore;
  private tabScroller: Scroller = new Scroller();
  private lastScrolledActiveTabId: string = '';
  private scrollTimerId: number = -1;

  private clearScrollTimer(): void {
    if (this.scrollTimerId !== -1) {
      clearTimeout(this.scrollTimerId);
      this.scrollTimerId = -1;
    }
  }

  aboutToDisappear(): void {
    this.clearScrollTimer();
  }

  @Computed
  get tabs(): OrbitSidePanelTab[] {
    return this.sidePanelStore.activeSnapshot.tabs;
  }

  @Computed
  get activeTabId(): string {
    return this.sidePanelStore.activeSnapshot.activeTabId;
  }

  @Monitor('sidePanelStore.stateRevision')
  onSidePanelTabsChanged(_mon: IMonitor): void {
    const activeId = this.activeTabId;
    if (activeId.length === 0) {
      this.clearScrollTimer();
      this.lastScrolledActiveTabId = '';
      return;
    }
    if (activeId === this.lastScrolledActiveTabId) {
      return;
    }
    this.lastScrolledActiveTabId = activeId;
    let idx = -1;
    for (let i = 0; i < this.tabs.length; i++) {
      if (this.tabs[i].tabId === activeId) {
        idx = i;
        break;
      }
    }
    this.clearScrollTimer();
    if (idx < 0) {
      return;
    }
    this.scrollTimerId = setTimeout((): void => {
      this.scrollTimerId = -1;
      if (this.tabs.length === 0) {
        return;
      }
      try {
        if (idx === 0) {
          this.tabScroller.scrollEdge(Edge.Start);
        } else if (idx >= this.tabs.length - 1) {
          this.tabScroller.scrollEdge(Edge.End);
        } else {
          this.tabScroller.scrollTo({
            xOffset: Math.max(0, idx * 104 - 40),
            yOffset: 0,
            animation: !this.store.shellStore.reducedMotion
          });
        }
      } catch (_err) {
        // Ignore transient scroller lifecycle errors.
      }
    }, 24);
  }

  private resolveTabDisplayLabel(tab: OrbitSidePanelTab): ResourceStr {
    if (tab.kind === 'subagent' && tab.tabId.startsWith('crew:')) {
      return $r('app.string.sidepanel_tile_subagent');
    }
    const localized = resolveSidePanelKindTitleRes(tab.kind);
    if (localized !== null) {
      return localized;
    }
    return tab.title;
  }

  private resolveTabAccessibilityTitle(tab: OrbitSidePanelTab): string {
    const label: ResourceStr = this.resolveTabDisplayLabel(tab);
    if (typeof label === 'string') {
      return label;
    }
    return this.store.resolveResourceText(label, tab.title);
  }

  private isTabUnseen(tabId: string): boolean {
    return this.store.sidePanelStore.activeSnapshot.unseenTabIds.indexOf(tabId) >= 0;
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Stack({ alignContent: Alignment.End }) {
          Scroll(this.tabScroller) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              ForEach(
                this.tabs,
                (tab: OrbitSidePanelTab): void => {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    if (isIndividualSubagentTab(tab)) {
                      OrbitSubagentTabAvatar({
                        tab: tab,
                        avatarSize: 18,
                        showStatusBadge: false,
                        cutoutColor: this.activeTabId === tab.tabId
                          ? this.store.palette.elevated
                          : this.store.palette.subtleSurface,
                        decorative: true
                      })
                    } else if (tab.kind === 'file' && tab.path !== null && tab.path.trim().length > 0) {
                      OrbitIcon({
                        icon: resolveSemanticFileSymbol(basenameOfPath(tab.path)),
                        iconSize: 13,
                        iconColor: this.activeTabId === tab.tabId
                          ? this.store.palette.iconPrimary
                          : this.store.palette.iconSecondary
                      })
                    } else if (isSidePanelKindSystemSymbol(tab.kind)) {
                      SymbolGlyph(resolveSidePanelKindSymbol(tab.kind))
                        .fontSize(14)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([
                          this.activeTabId === tab.tabId
                            ? this.store.palette.iconPrimary
                            : this.store.palette.iconSecondary
                        ])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .flexShrink(0)
                    } else {
                      OrbitIcon({
                        icon: resolveSidePanelKindSymbol(tab.kind),
                        iconSize: 13,
                        iconColor: this.activeTabId === tab.tabId
                          ? this.store.palette.iconPrimary
                          : this.store.palette.iconSecondary
                      })
                    }

                    Text(this.resolveTabDisplayLabel(tab))
                      .attributeModifier(
                        orbitTextMeta(
                          this.activeTabId === tab.tabId
                            ? this.store.palette.fgPrimary
                            : this.store.palette.fgSecondary,
                          this.activeTabId === tab.tabId ? FontWeight.Medium : FontWeight.Normal
                        )
                      )
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .constraintSize({ maxWidth: 120 })

                    if (this.isTabUnseen(tab.tabId)) {
                      Row()
                        .width(OrbitTokens.DOT_SIZE)
                        .height(OrbitTokens.DOT_SIZE)
                        .borderRadius(3)
                        .backgroundColor(this.store.palette.unreadBadge)
                    }

                    if (tab.closable) {
                      Button({ type: ButtonType.Circle, stateEffect: true }) {
                        SymbolGlyph($r('sys.symbol.xmark'))
                          .fontSize(12)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([this.store.palette.fgMuted])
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
                      .backgroundColor(Color.Transparent)
                      .accessibilityText(
                        $r('app.string.a11y_close_tab', this.resolveTabAccessibilityTitle(tab))
                      )
                      .onClick((): void => {
                        this.store.sidePanelStore.close(tab.tabId);
                        this.store.triggerHapticPreset('selection');
                      })
                    }
                  }
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: tab.closable ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .borderRadius(OrbitTokens.RADIUS_XL)
                  .attributeModifier(
                    orbitInteractiveRowBg(
                      this.activeTabId === tab.tabId
                        ? this.store.palette.elevated
                        : this.store.palette.subtleSurface,
                      this.store.palette.headerBtnPressed
                    )
                  )
                  .border({
                    width: OrbitTokens.HAIRLINE,
                    color: this.activeTabId === tab.tabId
                      ? this.store.palette.borderDefault
                      : Color.Transparent
                  })
                  .alignItems(VerticalAlign.Center)
                  .accessibilitySelected(this.activeTabId === tab.tabId)
                  .onClick((): void => {
                    this.store.sidePanelStore.activate(tab.tabId);
                    this.store.triggerHapticPreset('selection');
                  })
                },
                (tab: OrbitSidePanelTab): string => tab.tabId
              )
            }
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_LG })
            .alignItems(VerticalAlign.Center)
          }
          .align(Alignment.Start)
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })

          // Subtle right-edge fade mask before pinned `+` and `×` controls so tabs never clip harshly
          Row()
            .width(20)
            .height(OrbitTokens.HIT_COMPACT)
            .hitTestBehavior(HitTestMode.None)
            .linearGradient({
              direction: GradientDirection.Left,
              colors: [
                [this.store.palette.recessed, 0.0],
                [$r('app.color.orbit_surface_recessed_transparent'), 1.0]
              ]
            })
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })

        // Pinned `+` Launchpad button (always reachable regardless of open tab count)
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.plus'))
            .fontSize(OrbitTokens.MENU_SYMBOL_SIZE)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Medium)
            .fontColor([
              this.activeTabId.length === 0
                ? this.store.palette.onAccent
                : this.store.palette.iconPrimary
            ])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(
          this.activeTabId.length === 0
            ? this.store.palette.accentPrimaryFill
            : this.store.palette.subtleSurface
        )
        .accessibilityText($r('app.string.a11y_open_panel_launchpad'))
        .accessibilitySelected(this.activeTabId.length === 0)
        .onClick((): void => {
          this.store.sidePanelStore.openLaunchpad();
          this.store.triggerHapticPreset('selection');
        })

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(OrbitTokens.MENU_SYMBOL_SIZE)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([this.store.palette.iconPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .margin({ right: OrbitTokens.SPACE_MD })
        .accessibilityText($r('app.string.a11y_close_side_panel'))
        .onClick((): void => {
          this.onClosePanel();
        })
      }
      .width('100%')
      .constraintSize({ minHeight: this.isCompactSheet ? 52 : 48 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.store.palette.recessed)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(this.store.palette.hairline)
        .width('100%')
    }
    .width('100%')
  }
}
