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
  orbitTextMeta,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';

export function resolveSidePanelKindSymbol(kind: OrbitSidePanelKind): Resource {
  if (kind === 'review') {
    return $r('app.media.ic_lucide_file_diff');
  }
  if (kind === 'files') {
    return $r('app.media.ic_lucide_file');
  }
  if (kind === 'file') {
    return $r('app.media.ic_lucide_file_code_2');
  }
  if (kind === 'terminal') {
    return $r('app.media.ic_lucide_square_terminal');
  }
  if (kind === 'board') {
    return $r('app.media.ic_lucide_file_text');
  }
  if (kind === 'side_question') {
    return $r('app.media.ic_lucide_message_circle_question');
  }
  if (kind === 'subagent') {
    return $r('app.media.ic_lucide_users');
  }
  if (kind === 'peer') {
    return $r('app.media.ic_lucide_columns_2');
  }
  if (kind === 'briefing') {
    return $r('app.media.ic_lucide_layout_list');
  }
  return $r('app.media.ic_lucide_clock');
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
  if (kind === 'automations') {
    return $r('app.string.sidepanel_tile_automations');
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
    if (activeId.length === 0 || activeId === this.lastScrolledActiveTabId) {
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
    if (idx < 0) {
      return;
    }
    setTimeout(() => {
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

  private isTabUnseen(tabId: string): boolean {
    return this.store.sidePanelStore.activeSnapshot.unseenTabIds.indexOf(tabId) >= 0;
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        Stack({ alignContent: Alignment.End }) {
          Scroll(this.tabScroller) {
            Row({ space: OrbitTokens.SPACE_XS }) {
              ForEach(
                this.tabs,
                (tab: OrbitSidePanelTab) => {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    OrbitIcon({
                      icon: tab.kind === 'file' && tab.path !== null && tab.path.trim().length > 0
                        ? resolveSemanticFileSymbol(basenameOfPath(tab.path))
                        : resolveSidePanelKindSymbol(tab.kind),
                      iconSize: 13,
                      iconColor: this.activeTabId === tab.tabId
                        ? this.store.palette.iconPrimary
                        : this.store.palette.iconSecondary
                    })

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
                        OrbitIcon({
                          icon: $r('app.media.ic_lucide_x'),
                          iconSize: 11,
                          iconColor: this.store.palette.fgMuted
                        })
                      }
                      .width(28)
                      .height(28)
                      .responseRegion({ x: -6, y: -6, width: 40, height: 40 })
                      .padding(0)
                      .backgroundColor(Color.Transparent)
                      .accessibilityText($r('app.string.a11y_close_tab', tab.title))
                      .onClick(() => {
                        this.store.sidePanelStore.close(tab.tabId);
                        this.store.triggerHaptic('selection');
                      })
                    }
                  }
                  .constraintSize({ minHeight: 36 })
                  .padding({
                    left: OrbitTokens.SPACE_SM,
                    right: tab.closable ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .borderRadius(OrbitTokens.RADIUS_XL)
                  .backgroundColor(
                    this.activeTabId === tab.tabId
                      ? this.store.palette.elevated
                      : this.store.palette.subtleSurface
                  )
                  .border({
                    width: OrbitTokens.HAIRLINE,
                    color: this.activeTabId === tab.tabId
                      ? this.store.palette.borderDefault
                      : Color.Transparent
                  })
                  .alignItems(VerticalAlign.Center)
                  .onClick(() => {
                    this.store.sidePanelStore.activate(tab.tabId);
                    this.store.triggerHaptic('selection');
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
          OrbitIcon({
            icon: $r('app.media.ic_lucide_plus'),
            iconSize: 15,
            iconColor: this.activeTabId.length === 0
              ? this.store.palette.onAccent
              : this.store.palette.iconPrimary
          })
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
        .onClick(() => {
          this.store.sidePanelStore.openLaunchpad();
          this.store.triggerHaptic('selection');
        })

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_x'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .margin({ right: OrbitTokens.SPACE_MD })
        .accessibilityText($r('app.string.a11y_close_side_panel'))
        .onClick(() => {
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
