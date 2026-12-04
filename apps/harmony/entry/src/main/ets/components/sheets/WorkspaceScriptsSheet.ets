import {
  WorkspaceScriptInfoDto,
  formatWorkspaceScriptStatusSummary
} from '../../model/OrbitTypes';
import {
  openExternalLinkSmart,
  openExternalWebUrl
} from '../../model/OrbitDeviceBridge';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSheetTitle,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow
} from '../common/OrbitCommonControls';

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

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  private lastTargetSig: string = '';

  private targetSig(): string {
    return `${this.hostId}|${this.workspaceId}`;
  }

  aboutToAppear(): void {
    this.lastTargetSig = this.targetSig();
    this.refreshScripts();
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
  get scripts(): WorkspaceScriptInfoDto[] {
    const _rev = this.fleetStore.hostDetailRevision;
    const _panelRev = this.store.panelDataRevision;
    if (_rev < 0 || _panelRev < 0) {
      // Keep reactive V2 dependency on hostDetailRevision and panelDataRevision
    }
    return this.store.getWorkspaceScripts(this.hostId, this.workspaceId);
  }

  private statusDotColor(status: string): ResourceColor {
    const lower = status.toLowerCase();
    if (lower === 'running') {
      return this.store.palette.statusDirect;
    }
    if (lower === 'failed') {
      return this.store.palette.statusDanger;
    }
    return this.store.palette.fgMuted;
  }

  private statusLabelResource(status: string): Resource {
    const lower = status.toLowerCase();
    if (lower === 'running') {
      return $r('app.string.scripts_status_running');
    }
    if (lower === 'failed') {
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
  private renderProxyLinkMenu(proxyUrl: string) {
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
            openExternalWebUrl(this.getUIContext().getHostContext(), proxyUrl);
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
            this.store.copyToClipboard(proxyUrl, $r('app.string.stage_copied_link'));
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  build() {
    Column({ space: OrbitTokens.SPACE_MD }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          Text($r('app.string.scripts_title'))
            .attributeModifier(orbitTextSheetTitle(this.store.palette.fgPrimary, FontWeight.Bold))
            .maxLines(1)
          Text(this.title.length > 0 ? this.title : this.workspaceId)
            .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.action_refresh'))
        .onClick(() => {
          this.refreshScripts();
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
        .accessibilityText($r('app.string.action_close'))
        .onClick(() => {
          this.onClose();
        })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: OrbitTokens.SPACE_MD })
      .alignItems(VerticalAlign.Center)

      if (this.scripts.length === 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          OrbitIcon({
            icon: $r('app.media.ic_lucide_square_terminal'),
            iconSize: 26,
            iconColor: this.store.palette.fgMuted
          })
          Text($r('app.string.scripts_empty'))
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
            .textAlign(TextAlign.Center)
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          ForEach(
            this.scripts,
            (script: WorkspaceScriptInfoDto) => {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Row()
                    .width(9)
                    .height(9)
                    .borderRadius(4.5)
                    .backgroundColor(this.statusDotColor(script.status))
                    .flexShrink(0)

                  Column({ space: 2 }) {
                    Row({ space: OrbitTokens.SPACE_XS }) {
                      Text(script.name)
                        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .flexShrink(1)
                      Text(this.statusLabelResource(script.status))
                        .attributeModifier(orbitTextMeta(this.statusDotColor(script.status), FontWeight.Medium))
                        .maxLines(1)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    Text(formatWorkspaceScriptStatusSummary(script))
                      .attributeModifier(
                        orbitTextMono(
                          (script.last_error ?? '').length > 0
                            ? this.store.palette.statusDanger
                            : this.store.palette.fgMuted
                        )
                      )
                      .accessibilityDescription($r('app.string.scripts_status_summary_label'))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')

                    if ((script.proxy_url ?? '').trim().length > 0) {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Button({ type: ButtonType.Normal, stateEffect: true }) {
                          Row({ space: 4 }) {
                            OrbitIcon({
                              icon: $r('app.media.ic_lucide_arrow_up_right'),
                              iconSize: 12,
                              iconColor: this.store.palette.accentPrimary
                            })
                            Text((script.proxy_url ?? '').trim())
                              .attributeModifier(orbitTextMono(this.store.palette.accentPrimary, FontWeight.Medium))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .flexShrink(1)
                          }
                          .alignItems(VerticalAlign.Center)
                        }
                        .padding({ left: 0, right: 4, top: 2, bottom: 2 })
                        .backgroundColor(Color.Transparent)
                        .flexShrink(1)
                        .onClick(() => {
                          this.openScriptProxyUrl(script.proxy_url ?? '');
                        })

                        Button({ type: ButtonType.Circle, stateEffect: true }) {
                          OrbitIcon({
                            icon: $r('app.media.ic_lucide_ellipsis'),
                            iconSize: 13,
                            iconColor: this.store.palette.iconSecondary
                          })
                        }
                        .width(24)
                        .height(24)
                        .padding(0)
                        .backgroundColor(Color.Transparent)
                        .accessibilityText($r('app.string.browser_more_a11y'))
                        .bindMenu(this.renderProxyLinkMenu((script.proxy_url ?? '').trim()))
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  if (script.status.toLowerCase() === 'running') {
                    Button($r('app.string.scripts_stop'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft)
                      )
                      .height(30)
                      .padding({ left: 12, right: 12 })
                      .onClick(() => {
                        this.store.stopWorkspaceScript(this.hostId, this.workspaceId, script.name);
                      })
                  } else {
                    Button($r('app.string.scripts_start'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                      )
                      .height(30)
                      .padding({ left: 12, right: 12 })
                      .onClick(() => {
                        this.store.startWorkspaceScript(this.hostId, this.workspaceId, script.name);
                      })
                  }
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_MD)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
                .alignItems(VerticalAlign.Center)
              }
            },
            (script: WorkspaceScriptInfoDto): string =>
              `ws_script_${this.workspaceId}_${script.name}_${script.status}_${script.last_error ?? ''}`
          )
        }
        .width('100%')
        .layoutWeight(1)
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          bottom: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
        })
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.drawer)
  }
}
