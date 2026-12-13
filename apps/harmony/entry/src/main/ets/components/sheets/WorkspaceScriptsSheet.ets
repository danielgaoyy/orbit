import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import {
  WorkspaceScriptInfoDto,
  formatWorkspaceScriptStatusSummary
} from '../../model/OrbitTypes';
import {
  openExternalLinkSmart,
  openExternalWebUrl
} from '../../model/OrbitDeviceBridge';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitSurfaceModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitNativeMenuOptions,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitHeaderIconButton,
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard
} from '../common/OrbitCommonControls';

interface WorkspaceScriptRowVm {
  script: WorkspaceScriptInfoDto;
  normalizedStatus: string;
  isRunning: boolean;
  summary: string;
  hasError: boolean;
  proxyUrl: string;
}

/**
 * Scoped Workspace Dev Scripts Panel Sheet (PR-5).
 * Dispatches `requestWorkspaceScripts(hostId, workspaceId)` on appear and reads scripts
 * reactively from `hostDetail.workspace_scripts[workspaceId]` upon `host_changed` updates.
 */
@ComponentV2
export struct WorkspaceScriptsSheet {
  @Param hostId: string = '';
  @Param workspaceId: string = '';
  @Param title: string = '';
  @Event onClose: () => void = () => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private readonly fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  private lastTargetSig: string = '';
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  private sheetMounted: boolean = false;

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `workspace_scripts:${this.targetSig()}`,
        focusCooldownMs: 12_000,
        pollIntervalMs: 30_000,
        shouldSkip: (): boolean =>
          !this.sheetMounted || this.hostId.trim().length === 0 || this.workspaceId.trim().length === 0,
        onRevalidate: async (): Promise<void> => {
          this.refreshScripts();
        }
      });
    }
    return this.autoRevalidate;
  }

  private targetSig(): string {
    return `${this.hostId}|${this.workspaceId}`;
  }

  aboutToAppear(): void {
    this.sheetMounted = true;
    this.lastTargetSig = this.targetSig();
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.sheetMounted = false;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
  }

  @Monitor('hostId', 'workspaceId')
  onTargetChanged(_mon: IMonitor): void {
    const next = this.targetSig();
    if (next !== this.lastTargetSig) {
      this.lastTargetSig = next;
      this.refreshScripts();
    }
  }

  private refreshScripts(): void {
    const cleanHost = this.hostId.trim();
    const cleanWs = this.workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return;
    }
    this.store.ensureScopedHostDetailAsync(cleanHost);
    this.store.requestWorkspaceScripts(cleanHost, cleanWs);
  }

  @Computed
  get cardSurfaceMod(): OrbitSurfaceModifier {
    return OrbitTheme.raisedCard(this.store.palette);
  }

  @Computed
  get isLoadingScripts(): boolean {
    const _rev = this.fleetStore.hostDetailRevision;
    const _panelRev = this.store.panelDataRevision;
    if (_rev < 0 || _panelRev < 0) {
      return true;
    }
    const cleanHost = this.hostId.trim();
    const cleanWs = this.workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return false;
    }
    const detail = this.store.getScopedHostDetail(cleanHost);
    if (detail === null || detail.workspace_scripts === undefined || detail.workspace_scripts === null) {
      return true;
    }
    return !Array.isArray(detail.workspace_scripts[cleanWs]);
  }

  @Computed
  get scriptRows(): WorkspaceScriptRowVm[] {
    const _rev = this.fleetStore.hostDetailRevision;
    const _panelRev = this.store.panelDataRevision;
    if (_rev < 0 || _panelRev < 0) {
      // Keep reactive V2 dependency on hostDetailRevision and panelDataRevision
    }
    const list = this.store.getWorkspaceScripts(this.hostId, this.workspaceId);
    const out: WorkspaceScriptRowVm[] = [];
    for (let i = 0; i < list.length; i++) {
      const script = list[i];
      const normalizedStatus = script.status.toLowerCase();
      out.push({
        script: script,
        normalizedStatus: normalizedStatus,
        isRunning: normalizedStatus === 'running',
        summary: formatWorkspaceScriptStatusSummary(script),
        hasError: (script.last_error ?? '').length > 0,
        proxyUrl: (script.proxy_url ?? '').trim()
      });
    }
    return out;
  }

  private statusDotColor(normalizedStatus: string): ResourceColor {
    if (normalizedStatus === 'running') {
      return this.store.palette.statusDirect;
    }
    if (normalizedStatus === 'failed') {
      return this.store.palette.statusDanger;
    }
    return this.store.palette.fgMuted;
  }

  private statusLabelResource(normalizedStatus: string): Resource {
    if (normalizedStatus === 'running') {
      return $r('app.string.scripts_status_running');
    }
    if (normalizedStatus === 'failed') {
      return $r('app.string.scripts_status_failed');
    }
    return $r('app.string.scripts_status_stopped');
  }

  private openScriptProxyUrl(rawUrl: string): void {
    const clean = rawUrl.trim();
    if (clean.length === 0) {
      return;
    }
    openExternalLinkSmart(
      this.getUIContext().getHostContext(),
      clean,
      (url: string): void => {
        this.store.openExternalBrowserUrl(url);
      }
    );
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
  private renderProxyLinkMenu(proxyUrl: string): void {
    Menu() {
      MenuItemGroup() {
        MenuItem((): void => {
          this.renderMenuAction({
            icon: $r('sys.symbol.arrow_up_right'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.browser_open_in_system')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick((): void => {
            openExternalWebUrl(this.getUIContext().getHostContext(), proxyUrl);
          })

        MenuItem((): void => {
          this.renderMenuAction({
            icon: $r('sys.symbol.doc_text_on_doc_text'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.browser_copy_link')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick((): void => {
            this.store.copyToClipboard(proxyUrl, $r('app.string.stage_copied_link'));
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.scripts_title'),
        subtitle: this.title.length > 0 ? this.title : this.workspaceId,
        subtitleMono: true,
        onClose: (): void => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.onClose();
        }
      })

      if (this.isLoadingScripts) {
        Scroll() {
          Column({ space: OrbitTokens.SPACE_SM }) {
            OrbitSpinner({
              spinnerSize: 18,
              tone: 'secondary'
            })
            Text($r('app.string.common_loading'))
              .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
              .textAlign(TextAlign.Center)
          }
          .width('100%')
          .constraintSize({ minHeight: '100%' })
          .padding({
            left: OrbitTokens.SPACE_LG,
            right: OrbitTokens.SPACE_LG,
            top: OrbitTokens.SPACE_LG,
            bottom: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
          })
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      } else if (this.scriptRows.length === 0) {
        Scroll() {
          Column({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: OrbitGlyph.TERMINAL_SQUARE,
              iconSize: 26,
              iconColor: this.store.palette.fgMuted
            })
            Text($r('app.string.scripts_empty'))
              .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
              .textAlign(TextAlign.Center)
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          }
          .width('100%')
          .constraintSize({ minHeight: '100%' })
          .padding({
            left: OrbitTokens.SPACE_LG,
            right: OrbitTokens.SPACE_LG,
            top: OrbitTokens.SPACE_LG,
            bottom: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
          })
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          Repeat<WorkspaceScriptRowVm>(this.scriptRows)
            .each((ri: RepeatItem<WorkspaceScriptRowVm>): void => {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Row()
                    .width(9)
                    .height(9)
                    .borderRadius(4.5)
                    .backgroundColor(this.statusDotColor(ri.item.normalizedStatus))
                    .flexShrink(0)

                  Column({ space: 2 }) {
                    Row({ space: OrbitTokens.SPACE_XS }) {
                      Text(ri.item.script.name)
                        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .flexShrink(1)
                      Text(this.statusLabelResource(ri.item.normalizedStatus))
                        .attributeModifier(
                          orbitTextMeta(this.statusDotColor(ri.item.normalizedStatus), FontWeight.Medium)
                        )
                        .maxLines(1)
                        .flexShrink(0)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    Text(ri.item.summary)
                      .attributeModifier(
                        orbitTextMono(
                          ri.item.hasError
                            ? this.store.palette.statusDanger
                            : this.store.palette.fgMuted
                        )
                      )
                      .accessibilityDescription($r('app.string.scripts_status_summary_label'))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')

                    if (ri.item.proxyUrl.length > 0) {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Button({ type: ButtonType.Normal, stateEffect: true }) {
                          Row({ space: OrbitTokens.SPACE_XS }) {
                            SymbolGlyph($r('sys.symbol.arrow_up_right'))
                              .fontSize(12)
                              .minFontScale(1)
                              .maxFontScale(1)
                              .fontColor([this.store.palette.accentPrimary])
                              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                              .flexShrink(0)
                            Text(ri.item.proxyUrl)
                              .attributeModifier(orbitTextMono(this.store.palette.accentPrimary, FontWeight.Medium))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .wordBreak(WordBreak.BREAK_ALL)
                              .constraintSize({ minWidth: 0 })
                              .flexShrink(1)
                          }
                          .width('100%')
                          .justifyContent(FlexAlign.Start)
                          .alignItems(VerticalAlign.Center)
                          .clip(true)
                        }
                        .constraintSize({ minWidth: 0, minHeight: OrbitTokens.HIT_COMPACT })
                        .padding({
                          left: 0,
                          right: OrbitTokens.SPACE_XS,
                          top: OrbitTokens.SPACE_SM,
                          bottom: OrbitTokens.SPACE_SM
                        })
                        .borderRadius(OrbitTokens.RADIUS_SM)
                        .backgroundColor(Color.Transparent)
                        .clip(true)
                        .layoutWeight(1)
                        .onClick((): void => {
                          this.openScriptProxyUrl(ri.item.proxyUrl);
                        })

                        Button({ type: ButtonType.Circle, stateEffect: true }) {
                          SymbolGlyph($r('sys.symbol.more'))
                            .fontSize(18)
                            .minFontScale(1)
                            .maxFontScale(1)
                            .fontColor([this.store.palette.iconSecondary])
                            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        }
                        .width(OrbitTokens.HIT_COMPACT)
                        .height(OrbitTokens.HIT_COMPACT)
                        .padding(0)
                        .backgroundColor(Color.Transparent)
                        .flexShrink(0)
                        .accessibilityText($r('app.string.browser_more_a11y'))
                        .bindMenu(
                          this.renderProxyLinkMenu(ri.item.proxyUrl),
                          orbitNativeMenuOptions(Placement.BottomRight)
                        )
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  if (ri.item.isRunning) {
                    Button($r('app.string.scripts_stop'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft)
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({
                        left: OrbitTokens.SPACE_MD,
                        right: OrbitTokens.SPACE_MD,
                        top: OrbitTokens.SPACE_SM,
                        bottom: OrbitTokens.SPACE_SM
                      })
                      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                      .flexShrink(0)
                      .onClick((): void => {
                        this.store.stopWorkspaceScript(this.hostId, this.workspaceId, ri.item.script.name);
                      })
                  } else {
                    Button($r('app.string.scripts_start'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({
                        left: OrbitTokens.SPACE_MD,
                        right: OrbitTokens.SPACE_MD,
                        top: OrbitTokens.SPACE_SM,
                        bottom: OrbitTokens.SPACE_SM
                      })
                      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                      .flexShrink(0)
                      .onClick((): void => {
                        this.store.startWorkspaceScript(this.hostId, this.workspaceId, ri.item.script.name);
                      })
                  }
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_MD)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .attributeModifier(this.cardSurfaceMod)
                .alignItems(VerticalAlign.Center)
              }
            })
            .key((row: WorkspaceScriptRowVm): string => `ws_script_${this.workspaceId}_${row.script.name}`)
            .virtualScroll({ totalCount: this.scriptRows.length })
        }
        .width('100%')
        .layoutWeight(1)
        .cachedCount(6)
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_MD,
          bottom: 0
        })
        .contentEndOffset(Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp))
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.drawer)
  }
}
