import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  OrbitSidePanelKind,
  OrbitSidePanelTab,
  canonicalSideQuestionTabId
} from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitIcon } from '../common/OrbitCommonControls';
import {
  isSidePanelKindSystemSymbol,
  resolveSidePanelKindSymbol
} from './OrbitSidePanelTabBar';

interface OrbitLaunchpadTile {
  kind: OrbitSidePanelKind;
  titleRes: Resource;
  subtitleRes: Resource;
  fallbackTitle: string;
  requiresAgent: boolean;
}

const LAUNCHPAD_TILES: OrbitLaunchpadTile[] = [
  {
    kind: 'review',
    titleRes: $r('app.string.sidepanel_tile_review'),
    subtitleRes: $r('app.string.sidepanel_tile_review_sub'),
    fallbackTitle: 'Git Review',
    requiresAgent: false
  },
  {
    kind: 'files',
    titleRes: $r('app.string.sidepanel_tile_files'),
    subtitleRes: $r('app.string.sidepanel_tile_files_sub'),
    fallbackTitle: 'Files',
    requiresAgent: false
  },
  {
    kind: 'terminal',
    titleRes: $r('app.string.sidepanel_tile_terminal'),
    subtitleRes: $r('app.string.sidepanel_tile_terminal_sub'),
    fallbackTitle: 'Terminal',
    requiresAgent: false
  },
  {
    kind: 'board',
    titleRes: $r('app.string.sidepanel_tile_board'),
    subtitleRes: $r('app.string.sidepanel_tile_board_sub'),
    fallbackTitle: 'Board & Peers',
    requiresAgent: false
  },
  {
    kind: 'side_question',
    titleRes: $r('app.string.sidepanel_tile_side_question'),
    subtitleRes: $r('app.string.sidepanel_tile_side_question_sub'),
    fallbackTitle: 'Side Q&A',
    requiresAgent: false
  },
  {
    kind: 'subagent',
    titleRes: $r('app.string.sidepanel_tile_subagent'),
    subtitleRes: $r('app.string.sidepanel_tile_subagent_sub'),
    fallbackTitle: 'Subagent Crew',
    requiresAgent: true
  },
  {
    kind: 'briefing',
    titleRes: $r('app.string.sidepanel_tile_briefing'),
    subtitleRes: $r('app.string.sidepanel_tile_briefing_sub'),
    fallbackTitle: 'Briefing',
    requiresAgent: false
  }
];

/**
 * Side panel Launchpad rendered when `+` is tapped or no tab is active.
 * Strictly constructs tabs bound to its explicit `@Param` scope (`hostId`, `agentId`, `cwd`).
 */
@ComponentV2
export struct OrbitSidePanelLaunchpad {
  @Param boundHostId: string = '';
  @Param boundAgentId: string | null = null;
  @Param boundCwd: string | null = null;
  @Param compactSheetMode: boolean = false;

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    if (this.boundHostId.length > 0) {
      this.store.ensureScopedHostDetailAsync(this.boundHostId);
    }
  }

  @Computed
  get visibleTiles(): OrbitLaunchpadTile[] {
    const hasAgent = this.boundAgentId !== null && this.boundAgentId.length > 0;
    const out: OrbitLaunchpadTile[] = [];
    for (let i = 0; i < LAUNCHPAD_TILES.length; i++) {
      if (!LAUNCHPAD_TILES[i].requiresAgent || hasAgent) {
        out.push(LAUNCHPAD_TILES[i]);
      }
    }
    return out;
  }

  @Computed
  get canReopenClosed(): boolean {
    const _rev = this.store.sidePanelStore.stateRevision;
    return _rev >= 0 && this.store.sidePanelStore.activeSnapshot.closedTabs.length > 0;
  }

  private launchTile(tile: OrbitLaunchpadTile): void {
    if (this.boundHostId.length === 0) {
      this.store.showToastResource($r('app.string.toast_pair_or_select_host_first'), true);
      return;
    }
    const scopeKey = this.store.sidePanelStore.scopeKeyFor(this.boundHostId, this.boundAgentId);
    const tabId = tile.kind === 'subagent'
      ? `crew:${scopeKey}`
      : (tile.kind === 'side_question'
        ? canonicalSideQuestionTabId(scopeKey)
        : `${tile.kind}:${scopeKey}`);
    const rawWsId = tile.kind === 'board'
      ? this.store.resolveScopedWorkspaceId(this.boundHostId, this.boundCwd ?? '', this.boundAgentId)
      : '';
    const wsId = rawWsId.length > 0 ? rawWsId : null;

    const tab: OrbitSidePanelTab = {
      tabId: tabId,
      kind: tile.kind,
      hostId: this.boundHostId,
      agentId: tile.kind === 'briefing' ? null : this.boundAgentId,
      cwd: this.boundCwd,
      path: null,
      parentHostId: this.boundHostId,
      title: tile.fallbackTitle,
      closable: true,
      parentAgentId: this.boundAgentId,
      workspaceId: wsId,
      terminalSlot: tile.kind === 'terminal' ? 1 : null
    };
    this.store.sidePanelStore.openTab(tab, { source: 'user', activate: true });
    this.store.triggerHapticPreset('selection');
  }

  build() {
    Scroll() {
      Column({ space: OrbitTokens.SPACE_MD }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (!this.compactSheetMode) {
            Text($r('app.string.side_panel_launchpad_title'))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
          }
          Text($r('app.string.side_panel_launchpad_subtitle'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        Grid() {
          ForEach(
            this.visibleTiles,
            (tile: OrbitLaunchpadTile): void => {
              GridItem() {
                Button({ type: ButtonType.Normal, stateEffect: true }) {
                  Column({ space: OrbitTokens.SPACE_SM }) {
                    Stack({ alignContent: Alignment.Start }) {
                      if (isSidePanelKindSystemSymbol(tile.kind)) {
                        SymbolGlyph(resolveSidePanelKindSymbol(tile.kind))
                          .fontSize(20)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([this.store.palette.iconPrimary])
                          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      } else {
                        OrbitIcon({
                          icon: resolveSidePanelKindSymbol(tile.kind),
                          iconSize: 18,
                          iconColor: this.store.palette.iconPrimary
                        })
                      }
                    }
                    .width(20)
                    .height(20)

                    Column({ space: OrbitTokens.SPACE_MICRO }) {
                      Text(tile.titleRes)
                        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(tile.subtitleRes)
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
                  }
                  .width('100%')
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .constraintSize({ minHeight: 82 })
                .padding(OrbitTokens.SPACE_MD)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
                .accessibilityText(tile.titleRes)
                .onClick(() => {
                  this.launchTile(tile);
                })
              }
            },
            (tile: OrbitLaunchpadTile): string => tile.kind
          )
        }
        .columnsTemplate('1fr 1fr')
        .columnsGap(OrbitTokens.SPACE_SM)
        .rowsGap(OrbitTokens.SPACE_SM)
        .width('100%')

        if (this.canReopenClosed) {
          Button({ type: ButtonType.Normal, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              SymbolGlyph($r('sys.symbol.arrow_counterclockwise'))
                .fontSize(16)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([this.store.palette.iconSecondary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
              Text($r('app.string.side_panel_reopen_closed'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .backgroundColor(this.store.palette.subtleSurface)
          .onClick(() => {
            this.store.sidePanelStore.reopenLast();
            this.store.triggerHapticPreset('selection');
          })
        }
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_MD,
        bottom: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
      })
    }
    .align(Alignment.TopStart)
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.None)
    .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
    .backgroundColor(this.store.palette.canvas)
  }
}
