import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  HostCardDto,
  formatRouteModeLabel
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  ORBIT_INLINE_PILL_HIT_REGIONS,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitInteractiveRowBg,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
  orbitSwitchPointColor,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitSectionHeader,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource,
  resolveHostStatusColor
} from '../common/OrbitCommonControls';
import {
  ORBIT_ROUTE_MODES,
  OrbitSettingsControlBinding,
  createSettingsControlBinding,
  isSettingsControlBindingActive,
  resolveSettingsDetailSafeLeftVp
} from './OrbitSettingsNavModel';

const HOST_ICON_SLOT_VP: number = 20;
const HOST_ROW_DIVIDER_START_VP: number =
  OrbitTokens.SPACE_LG + HOST_ICON_SLOT_VP + OrbitTokens.SPACE_MD;
const SETTINGS_QR_SIZE_VP: number = 192;

interface HostsRowBinding {
  host: HostCardDto;
  control: OrbitSettingsControlBinding;
}

@ComponentV2
struct OrbitSettingsHostRow {
  @Param hostId: string = '';
  @Param control: OrbitSettingsControlBinding = createSettingsControlBinding('', 0, 0, 0, '');
  @Event onSelectHost: (hostId: string, control: OrbitSettingsControlBinding) => void =
    (_hostId: string, _control: OrbitSettingsControlBinding): void => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  @Computed
  get host(): HostCardDto | null {
    for (let i = 0; i < this.store.hosts.length; i++) {
      if (this.store.hosts[i].host_id === this.hostId) {
        return this.store.hosts[i];
      }
    }
    return null;
  }

  build() {
    ListItem() {
      if (this.host !== null) {
        Row({ space: OrbitTokens.SPACE_MD }) {
          Row() {
            Row()
              .width(8)
              .height(8)
              .borderRadius(4)
              .backgroundColor(resolveHostStatusColor(this.host, this.store))
          }
          .width(HOST_ICON_SLOT_VP)
          .justifyContent(FlexAlign.Center)
          .flexShrink(0)

          Column({ space: 2 }) {
            Row({ space: 6 }) {
              Text(this.host.display_name)
                .attributeModifier(
                  orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium)
                )
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .wordBreak(WordBreak.BREAK_ALL)
                .constraintSize({ minWidth: 0 })
                .flexShrink(1)

              if (this.host.host_id === this.store.selectedHostId && this.store.hosts.length > 1) {
                Text($r('app.string.settings_hosts_active_badge'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                  .flexShrink(0)
                  .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .backgroundColor(ORBIT_COLOR.subtleSurface)
              }
            }
            .width('100%')
            .justifyContent(FlexAlign.Start)
            .alignItems(VerticalAlign.Center)
            .clip(true)

            Row({ space: 4 }) {
              Text(connectionStateResource(this.host.connection_state, this.host.via_ssh_tunnel))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ minWidth: 0 })
                .flexShrink(1)
              if (this.host.last_ping_ms !== null) {
                Text(`· ${this.host.last_ping_ms} ms`)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .fontFeature('"tnum" 1')
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                  .flexShrink(0)
              }
            }
            .width('100%')
            .justifyContent(FlexAlign.Start)
            .alignItems(VerticalAlign.Center)
            .clip(true)
          }
          .alignItems(HorizontalAlign.Start)
          .constraintSize({ minWidth: 0 })
          .clip(true)
          .layoutWeight(1)

          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.fgMuted])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
            .flexShrink(0)
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .justifyContent(FlexAlign.Start)
        .alignItems(VerticalAlign.Center)
        .focusable(true)
        .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
        .hoverEffect(HoverEffect.Highlight)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilitySelected(this.host.host_id === this.store.selectedHostId)
        .onClick((): void => {
          this.onSelectHost(this.hostId, this.control);
        })
      }
    }
    .width('100%')
  }
}

/**
 * Shared pairing / device-link QR card (`192×192vp` on the 4vp grid).
 * Reuses existing dual-mode `$r('app.color.*')` tokens (`orbit_terminal_bg` #121318/#0E1015 for
 * dark scanner-readable modules and `orbit_terminal_fg` #F1F2F7 for a glare-tamed quiet zone)
 * paired with a subtle hairline border so Light mode separates cleanly from `listCard` (#FFFFFF).
 */
@ComponentV2
struct OrbitSettingsQrCard {
  @Param @Require qrContent: string;
  @Param @Require qrAccessibilityLabel: Resource;
  @Param @Require copyLabel: Resource;
  @Param hideLabel: Resource = $r('app.string.common_hide');
  @Param warningText: Resource | undefined = undefined;
  @Event onCopy: () => void = (): void => {};
  @Event onHide: () => void = (): void => {};

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Column() {
        QRCode(this.qrContent)
          .width(SETTINGS_QR_SIZE_VP)
          .height(SETTINGS_QR_SIZE_VP)
          .color(ORBIT_COLOR.terminalBg)
          .backgroundColor(ORBIT_COLOR.terminalFg)
          .accessibilityText(this.qrAccessibilityLabel)
      }
      .padding(OrbitTokens.SPACE_MD)
      .backgroundColor(ORBIT_COLOR.terminalFg)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })

      if (this.warningText !== undefined) {
        Text(this.warningText)
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .textAlign(TextAlign.Center)
          .width('100%')
      }

      Row({ space: OrbitTokens.SPACE_SM }) {
        Button(this.copyLabel, { type: ButtonType.Capsule, controlSize: ControlSize.SMALL, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
          )
          .labelStyle({
            maxLines: 1,
            overflow: TextOverflow.Ellipsis,
            font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
          })
          .controlSize(ControlSize.SMALL)
          .fontSize(OrbitTokens.FONT_META)
          .height(OrbitTokens.CONTROL_PILL_SM)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
          .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
          .layoutWeight(1)
          .accessibilityText(this.copyLabel)
          .onClick((): void => {
            this.onCopy();
          })

        Button(this.hideLabel, { type: ButtonType.Capsule, controlSize: ControlSize.SMALL, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
          )
          .labelStyle({
            maxLines: 1,
            overflow: TextOverflow.Ellipsis,
            font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
          })
          .controlSize(ControlSize.SMALL)
          .fontSize(OrbitTokens.FONT_META)
          .height(OrbitTokens.CONTROL_PILL_SM)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
          .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
          .flexShrink(0)
          .accessibilityText(this.hideLabel)
          .onClick((): void => {
            this.onHide();
          })
      }
      .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
  }
}

function connectionStateResource(state: string, viaSsh: boolean): Resource {
  if (state === 'online_direct') {
    return viaSsh ? $r('app.string.conn_state_ssh_tunnel') : $r('app.string.conn_state_lan_direct');
  }
  if (state === 'online_relay') {
    return $r('app.string.conn_state_e2ee_relay');
  }
  if (state === 'connecting_direct') {
    return $r('app.string.conn_state_connecting');
  }
  if (state === 'connecting_relay') {
    return $r('app.string.conn_state_relaying');
  }
  return $r('app.string.conn_state_offline');
}

@ComponentV2
export struct OrbitSettingsHostsPage {
  @Event onSelectHostDetail: (hostId: string) => void = (_hostId: string) => {};
  @Event onOpenPairHost: () => void = () => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  @Local private fleetRelayDraft: string = '';
  @Local private visibleEpoch: number = 1;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: 'settings_hosts',
        focusCooldownMs: 6000,
        pollIntervalMs: 8000,
        onRevalidate: async (): Promise<void> => {
          await this.store.revalidateFleetAsync(true);
        }
      });
    }
    return this.autoRevalidate;
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.visibleEpoch += 1;
    for (let i = 0; i < this.store.hosts.length; i++) {
      const url = this.store.hosts[i].relay_url;
      if (url !== null && url.trim().length > 0) {
        this.fleetRelayDraft = url.trim();
        break;
      }
    }
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
  }

  @Computed
  get hostsPairBindings(): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.store.selectedHostId.trim(),
        this.store.hostSelectionEpoch,
        0,
        this.visibleEpoch,
        'hosts_pair'
      )
    ];
  }

  @Computed
  get hostsRelayBindings(): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.store.selectedHostId.trim(),
        this.store.hostSelectionEpoch,
        0,
        this.visibleEpoch,
        'hosts_relay'
      )
    ];
  }

  private isHostsControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.store.selectedHostId.trim(),
      this.store.hostSelectionEpoch,
      0,
      binding.scopeKey
    );
  }

  @Computed
  get boundHosts(): HostsRowBinding[] {
    const control = createSettingsControlBinding(
      this.store.selectedHostId.trim(),
      this.store.hostSelectionEpoch,
      0,
      this.visibleEpoch,
      'hosts_row'
    );
    const out: HostsRowBinding[] = [];
    for (let i = 0; i < this.store.hosts.length; i++) {
      out.push({ host: this.store.hosts[i], control: control });
    }
    return out;
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        List({ space: 0 }) {
          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.settings_hosts_paired_section'), isFirst: true })
          }

          ListItemGroup() {
            if (this.store.hosts.length === 0) {
              ListItem() {
                Row() {
                  Text($r('app.string.settings_hosts_empty'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .justifyContent(FlexAlign.Start)
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
            } else {
              ForEach(
                this.boundHosts,
                (entry: HostsRowBinding): void => {
                  OrbitSettingsHostRow({
                    hostId: entry.host.host_id,
                    control: entry.control,
                    onSelectHost: (hostId: string, control: OrbitSettingsControlBinding): void => {
                      if (!this.isHostsControlActive(control)) {
                        return;
                      }
                      this.store.triggerHapticPreset('selection');
                      this.onSelectHostDetail(hostId);
                    }
                  })
                },
                (entry: HostsRowBinding): string =>
                  `settings_host_${entry.control.renderKey}_${entry.host.host_id}`
              )
            }

            ForEach(
              this.hostsPairBindings,
              (ctrl: OrbitSettingsControlBinding): void => {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_MD }) {
                    Row() {
                      SymbolGlyph($r('sys.symbol.qrcode'))
                        .fontSize(OrbitTokens.SIDEBAR_SYMBOL_SIZE)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.accentPrimary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .accessibilityLevel('no')
                    }
                    .width(HOST_ICON_SLOT_VP)
                    .justifyContent(FlexAlign.Center)
                    .flexShrink(0)

                    Text($r('app.string.settings_pair_new_host'))
                      .attributeModifier(
                        orbitTextSubhead(ORBIT_COLOR.accentPrimary, FontWeight.Medium)
                      )
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .constraintSize({ minWidth: 0 })
                      .layoutWeight(1)
                      .textAlign(TextAlign.Start)

                    SymbolGlyph($r('sys.symbol.chevron_right'))
                      .fontSize(14)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([ORBIT_COLOR.fgMuted])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .accessibilityLevel('no')
                      .flexShrink(0)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .justifyContent(FlexAlign.Start)
                  .alignItems(VerticalAlign.Center)
                  .focusable(true)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .onClick((): void => {
                    if (!this.isHostsControlActive(ctrl)) {
                      return;
                    }
                    this.store.triggerHapticPreset('selection');
                    this.onOpenPairHost();
                  })
                }
                .width('100%')
              },
              (ctrl: OrbitSettingsControlBinding): string => `hosts_pair_${ctrl.renderKey}`
            )
          }
          .width('100%')
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .clip(true)
          .divider({
            strokeWidth: OrbitTokens.HAIRLINE,
            color: ORBIT_COLOR.hairline,
            startMargin: HOST_ROW_DIVIDER_START_VP,
            endMargin: OrbitTokens.SPACE_LG
          })

          // One-Click Fleet Relay Sync
          if (this.store.hosts.length > 0) {
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_fleet_relay_section') })
            }

            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.settings_fleet_relay_hint'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')

                ForEach(
                  this.hostsRelayBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      TextInput({
                        placeholder: $r('app.string.settings_relay_url_placeholder'),
                        text: this.fleetRelayDraft
                      })
                        .attributeModifier(
                          orbitInputMono(
                            ORBIT_COLOR.fgPrimary,
                            ORBIT_COLOR.fgMuted,
                            ORBIT_COLOR.subtleSurface
                          )
                        )
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .borderRadius(OrbitTokens.RADIUS_MD)
                        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                        .width('100%')
                        .accessibilityText($r('app.string.settings_fleet_relay_input_a11y'))
                        .onChange((val: string): void => {
                          if (!this.isHostsControlActive(ctrl)) {
                            return;
                          }
                          this.fleetRelayDraft = val;
                        })

                      Button($r('app.string.settings_apply_relay_fleet'), { type: ButtonType.Normal, stateEffect: true })
                        .attributeModifier(
                          orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                        )
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .borderRadius(OrbitTokens.RADIUS_MD)
                        .accessibilityText($r('app.string.settings_apply_relay_fleet'))
                        .onClick((): void => {
                          if (!this.isHostsControlActive(ctrl)) {
                            return;
                          }
                          dismissHarmonyKeyboard(this.getUIContext());
                          const res = this.store.applyRelayToFleetScoped(this.fleetRelayDraft);
                          if (!this.isHostsControlActive(ctrl)) {
                            return;
                          }
                          if (res.ok && res.data !== null) {
                            this.store.showToastResource($r('app.string.settings_apply_relay_fleet_done', res.data), false);
                            this.store.triggerHapticPreset('success');
                          } else {
                            const detail = res.errorDetail.trim();
                            this.store.showActionErrorToast(
                              detail,
                              $r('app.string.settings_apply_relay_fleet_failed'),
                              detail.length > 0 ? $r('app.string.settings_apply_relay_fleet_failed_detail', detail) : undefined
                            );
                            this.store.triggerHapticPreset('warning');
                          }
                        })
                    }
                    .width('100%')
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `hosts_relay_${ctrl.renderKey}`
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Start)
            }
          }
        }
        .width('100%')
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_XS,
          bottom: 0
        })
        .contentEndOffset(Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp))
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (
              (this.store.keyboardHeightVp > 0 || this.store.shellStore.isTextInputFocused) &&
              isUserInitiatedScrollSource(scrollSource) &&
              Math.abs(scrollOffset) > 1
            ) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_hosts'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = !this.pageVisible;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
      }
      this.ensureAutoRevalidate().setVisible(true);
    })
    .onHidden((): void => {
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.autoRevalidate?.setVisible(false);
    })
  }
}

@ComponentV2
export struct OrbitSettingsHostDetailPage {
  @Param hostId: string = '';
  @Event onPopBack: () => void = () => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  @Local private customNameDraft: string = '';
  @Local private routeModeDraft: string = 'auto';
  @Local private directEndpointDraft: string = '';
  @Local private relayUrlDraft: string = '';
  @Local private exportedPairingUri: string = '';
  @Local private exportedForHostId: string = '';
  @Local private visibleEpoch: number = 1;
  @Local private hostBindEpoch: number = 1;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;
  @Local private routeModeItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.settings_route_auto') },
    { text: $r('app.string.settings_route_direct') },
    { text: $r('app.string.settings_route_relay') }
  ]);

  @Computed
  get host(): HostCardDto | null {
    for (let i = 0; i < this.store.hosts.length; i++) {
      if (this.store.hosts[i].host_id === this.hostId) {
        return this.store.hosts[i];
      }
    }
    return null;
  }

  @Computed
  get routeModeIndex(): number {
    return ORBIT_ROUTE_MODES.indexOf(this.routeModeDraft);
  }

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `host_detail:${this.hostId.trim()}`,
        focusCooldownMs: 6000,
        pollIntervalMs: 8000,
        shouldSkip: (): boolean => this.hostId.trim().length === 0,
        onRevalidate: async (): Promise<void> => {
          const target = this.hostId.trim();
          if (target.length === 0) {
            return;
          }
          await this.store.revalidateHostDetailAsync(target);
        }
      });
    }
    return this.autoRevalidate;
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.visibleEpoch += 1;
    this.syncDraftsForHost();
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
  }

  @Monitor('hostId')
  onHostIdChanged(_mon: IMonitor): void {
    this.hostBindEpoch += 1;
    // Clear any exported pairing QR from a previous host immediately
    this.exportedPairingUri = '';
    this.exportedForHostId = '';
    this.syncDraftsForHost();
    this.ensureAutoRevalidate().update({
      scopeKey: `host_detail:${this.hostId.trim()}`
    });
  }

  private syncDraftsForHost(targetHost: HostCardDto | null = this.host): void {
    const h = targetHost;
    if (h === null) {
      return;
    }
    this.customNameDraft = h.custom_name ?? '';
    this.routeModeDraft = h.route_mode;
    this.directEndpointDraft = h.custom_direct_endpoint ?? '';
    this.relayUrlDraft = h.relay_url ?? '';
  }

  private displayNamePlaceholder(host: HostCardDto | null): string {
    if (host === null) {
      return '';
    }
    if (host.custom_name === null || host.custom_name.trim().length === 0) {
      return host.display_name.trim().length > 0 ? host.display_name : host.hostname;
    }
    if (host.ssh_alias !== null && host.ssh_alias.trim().length > 0) {
      return host.ssh_alias.trim();
    }
    return host.hostname;
  }

  @Computed
  get requiresReconnectOnSave(): boolean {
    const h = this.host;
    if (h === null) {
      return true;
    }
    if (this.routeModeDraft !== h.route_mode) {
      return true;
    }
    if (this.directEndpointDraft.trim() !== (h.custom_direct_endpoint ?? '').trim()) {
      return true;
    }
    if (this.relayUrlDraft.trim() !== (h.relay_url ?? '').trim()) {
      return true;
    }
    return false;
  }

  private daemonSummary(host: HostCardDto): string {
    const parts: string[] = [];
    if (host.daemon_version !== null && host.daemon_version.length > 0) {
      parts.push(host.daemon_version.startsWith('v') ? host.daemon_version : `v${host.daemon_version}`);
    }
    if (host.os_arch !== null && host.os_arch.length > 0) {
      parts.push(host.os_arch);
    }
    return parts.length > 0 ? parts.join(' · ') : '—';
  }

  private hostDetailControl(scopeKey: string): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.hostId,
        this.store.hostSelectionEpoch,
        this.hostBindEpoch,
        this.visibleEpoch,
        scopeKey
      )
    ];
  }

  @Computed get reconnectBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_reconnect');
  }
  @Computed get pubkeyBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_pubkey');
  }
  @Computed get upgradeBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_upgrade');
  }
  @Computed get switchBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_switch');
  }
  @Computed get qrActionsBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_qr_actions');
  }
  @Computed get qrShowBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_qr');
  }
  @Computed get routeModeBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_route_mode');
  }
  @Computed get nameInputBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_input_name');
  }
  @Computed get directInputBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_input_direct');
  }
  @Computed get relayInputBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_input_relay');
  }
  @Computed get saveBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_save');
  }
  @Computed get removeBindings(): OrbitSettingsControlBinding[] {
    return this.hostDetailControl('host_remove');
  }

  private isHostDetailControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.hostId,
      this.store.hostSelectionEpoch,
      this.hostBindEpoch,
      binding.scopeKey
    );
  }

  private selectRouteMode(binding: OrbitSettingsControlBinding, idx: number): void {
    if (!this.isHostDetailControlActive(binding)) {
      return;
    }
    if (idx >= 0 && idx < ORBIT_ROUTE_MODES.length) {
      this.routeModeDraft = ORBIT_ROUTE_MODES[idx];
      this.store.triggerHapticPreset('selection');
    }
  }

  private generatePairingQr(host: HostCardDto, binding: OrbitSettingsControlBinding): void {
    if (!this.isHostDetailControlActive(binding) || host.host_id !== binding.hostId) {
      return;
    }
    const targetId = binding.hostId;
    const res = this.store.exportHostPairingUriScoped(targetId);
    if (!this.isHostDetailControlActive(binding)) {
      return;
    }
    if (res.ok && res.data !== null) {
      this.exportedPairingUri = res.data;
      this.exportedForHostId = targetId;
      this.store.triggerHapticPreset('success');
    } else {
      this.exportedPairingUri = '';
      this.exportedForHostId = '';
      const detail = res.errorDetail.trim();
      this.store.showActionErrorToast(
        detail,
        $r('app.string.settings_export_pairing_failed'),
        detail.length > 0 ? $r('app.string.settings_export_pairing_failed_detail', detail) : undefined
      );
      this.store.triggerHapticPreset('warning');
    }
  }

  private confirmUpgradeHostDaemon(host: HostCardDto, binding: OrbitSettingsControlBinding): void {
    if (!this.isHostDetailControlActive(binding) || host.host_id !== binding.hostId) {
      return;
    }
    const capturedHostId = binding.hostId;
    const hostLabel = host.display_name.trim().length > 0 ? host.display_name.trim() : host.host_id;
    this.getUIContext().showAlertDialog({
      title: $r('app.string.settings_upgrade_daemon_confirm_title', hostLabel),
      message: $r('app.string.settings_upgrade_daemon_confirm_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: $r('app.string.settings_upgrade_daemon'),
        fontColor: ORBIT_COLOR.accentPrimary,
        action: (): void => {
          if (!this.isHostDetailControlActive(binding)) {
            return;
          }
          this.store.triggerHapticPreset('action');
          this.store.upgradeHostDaemon(capturedHostId);
        }
      }
    });
  }

  private confirmRemoveHost(host: HostCardDto, binding: OrbitSettingsControlBinding): void {
    if (!this.isHostDetailControlActive(binding) || host.host_id !== binding.hostId) {
      return;
    }
    const capturedHostId = binding.hostId;
    this.getUIContext().showAlertDialog({
      title: $r('app.string.settings_remove_host_title', host.display_name),
      message: $r('app.string.settings_remove_host_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: $r('app.string.settings_remove_host_confirm'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          if (!this.isHostDetailControlActive(binding)) {
            return;
          }
          const removingLast = this.store.hosts.length <= 1;
          this.store.triggerHapticPreset('warning');
          this.store.removeHost(capturedHostId);
          this.onPopBack();
          if (removingLast) {
            this.store.showHostSettingsSheet = false;
          }
        }
      }
    });
  }

  build() {
    NavDestination() {
      if (this.host === null) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Text($r('app.string.settings_host_not_found'))
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        }
        .width('100%')
        .height('100%')
        .padding(OrbitTokens.SPACE_XL)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        Column({ space: 0 }) {
          List({ space: 0 }) {
            // 1. Diagnostics
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_host_diagnostics'), isFirst: true })
            }

            ListItemGroup() {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Row()
                    .width(8)
                    .height(8)
                    .borderRadius(4)
                    .backgroundColor(resolveHostStatusColor(this.host, this.store))
                    .flexShrink(0)

                  Text(connectionStateResource(this.host.connection_state, this.host.via_ssh_tunnel))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)

                  ForEach(
                    this.reconnectBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      Button($r('app.string.action_reconnect'), {
                        type: ButtonType.Capsule,
                        controlSize: ControlSize.SMALL,
                        stateEffect: true
                      })
                        .attributeModifier(
                          orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                        )
                        .labelStyle({
                          maxLines: 1,
                          overflow: TextOverflow.Ellipsis,
                          font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                        })
                        .controlSize(ControlSize.SMALL)
                        .fontSize(OrbitTokens.FONT_META)
                        .height(OrbitTokens.CONTROL_PILL_SM)
                        .padding({
                          left: OrbitTokens.SPACE_MD,
                          right: OrbitTokens.SPACE_MD,
                          top: 0,
                          bottom: 0
                        })
                        .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
                        .flexShrink(0)
                        .accessibilityText($r('app.string.action_reconnect'))
                        .onClick((): void => {
                          if (!this.isHostDetailControlActive(ctrl) || ctrl.hostId.length === 0) {
                            return;
                          }
                          this.store.triggerHapticPreset('action');
                          this.store.reconnectHost(ctrl.hostId);
                        })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `host_reconn_${ctrl.renderKey}`
                  )
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .alignItems(VerticalAlign.Center)
              }

              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text($r('app.string.settings_host_latency'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .flexShrink(0)
                  Text(this.host.last_ping_ms !== null ? `${this.host.last_ping_ms} ms` : '—')
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                    .fontFeature('"tnum" 1')
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .textAlign(TextAlign.End)
                    .layoutWeight(1)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .alignItems(VerticalAlign.Center)
                .accessibilityGroup(true)
              }

              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text($r('app.string.settings_host_daemon'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .flexShrink(0)
                  Text(this.daemonSummary(this.host))
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                    .fontFeature('"tnum" 1')
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .textAlign(TextAlign.End)
                    .layoutWeight(1)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .alignItems(VerticalAlign.Center)
                .accessibilityGroup(true)
              }

              ForEach(
                this.pubkeyBindings,
                (ctrl: OrbitSettingsControlBinding): void => {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text($r('app.string.settings_host_pubkey'))
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .flexShrink(0)
                      Text(this.host !== null ? this.host.daemon_pubkey_b64 : '')
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.CENTER)
                        .textAlign(TextAlign.End)
                        .layoutWeight(1)
                      SymbolGlyph($r('sys.symbol.doc_text_on_doc_text'))
                        .fontSize(14)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.iconSecondary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .accessibilityLevel('no')
                        .flexShrink(0)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .alignItems(VerticalAlign.Center)
                    .focusable(true)
                    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                    .hoverEffect(HoverEffect.Highlight)
                    .accessibilityGroup(true)
                    .accessibilityRole(AccessibilityRoleType.BUTTON)
                    .accessibilityDescription($r('app.string.action_copy'))
                    .onClick((): void => {
                      if (
                        !this.isHostDetailControlActive(ctrl) ||
                        this.host === null ||
                        this.host.host_id !== ctrl.hostId
                      ) {
                        return;
                      }
                      this.store.copyToClipboard(this.host.daemon_pubkey_b64);
                    })
                  }
                },
                (ctrl: OrbitSettingsControlBinding): string => `host_pubkey_${ctrl.renderKey}`
              )

              if (this.host.last_error !== null && this.host.last_error.length > 0) {
                ListItem() {
                  Text(this.host.last_error)
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.statusDanger))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .copyOption(CopyOptions.LocalDevice)
                    .width('100%')
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                }
              }

              ForEach(
                this.upgradeBindings,
                (ctrl: OrbitSettingsControlBinding): void => {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text($r('app.string.settings_upgrade_daemon'))
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ minWidth: 0 })
                        .textAlign(TextAlign.Start)
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .alignItems(VerticalAlign.Center)
                    .focusable(true)
                    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                    .hoverEffect(HoverEffect.Highlight)
                    .accessibilityGroup(true)
                    .accessibilityRole(AccessibilityRoleType.BUTTON)
                    .onClick((): void => {
                      if (!this.isHostDetailControlActive(ctrl) || ctrl.hostId.length === 0 || this.host === null) {
                        return;
                      }
                      this.confirmUpgradeHostDaemon(this.host, ctrl);
                    })
                  }
                },
                (ctrl: OrbitSettingsControlBinding): string => `host_upg_${ctrl.renderKey}`
              )

              if (this.host.host_id !== this.store.selectedHostId) {
                ForEach(
                  this.switchBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    ListItem() {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Text($r('app.string.settings_switch_host'))
                          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .constraintSize({ minWidth: 0 })
                          .textAlign(TextAlign.Start)
                          .layoutWeight(1)
                      }
                      .width('100%')
                      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                      .padding({
                        left: OrbitTokens.SPACE_LG,
                        right: OrbitTokens.SPACE_LG,
                        top: OrbitTokens.SPACE_SM,
                        bottom: OrbitTokens.SPACE_SM
                      })
                      .alignItems(VerticalAlign.Center)
                      .focusable(true)
                      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                      .hoverEffect(HoverEffect.Highlight)
                      .accessibilityGroup(true)
                      .accessibilityRole(AccessibilityRoleType.BUTTON)
                      .onClick((): void => {
                        if (
                          !this.isHostDetailControlActive(ctrl) ||
                          this.host === null ||
                          this.host.host_id !== ctrl.hostId
                        ) {
                          return;
                        }
                        this.store.selectHost(ctrl.hostId);
                        this.onPopBack();
                        this.store.triggerHapticPreset('selection');
                      })
                    }
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `host_sw_${ctrl.renderKey}`
                )
              }
            }
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .clip(true)
            .divider({
              strokeWidth: OrbitTokens.HAIRLINE,
              color: ORBIT_COLOR.hairline,
              startMargin: OrbitTokens.SPACE_LG,
              endMargin: OrbitTokens.SPACE_LG
            })

            // 2. Share Pairing URI / QR Code
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_share_pairing_section') })
            }

            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.settings_share_pairing_desc'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')

                if (
                  this.exportedPairingUri.length > 0 &&
                  this.exportedForHostId === this.host.host_id
                ) {
                  ForEach(
                    this.qrActionsBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      OrbitSettingsQrCard({
                        qrContent: this.exportedPairingUri,
                        qrAccessibilityLabel: $r('app.string.settings_show_pairing_qr'),
                        copyLabel: $r('app.string.settings_copy_pairing_uri'),
                        hideLabel: $r('app.string.common_hide'),
                        warningText: $r('app.string.settings_pairing_qr_warning'),
                        onCopy: (): void => {
                          if (
                            !this.isHostDetailControlActive(ctrl) ||
                            this.exportedForHostId !== ctrl.hostId ||
                            this.exportedPairingUri.length === 0
                          ) {
                            return;
                          }
                          this.store.copyToClipboard(this.exportedPairingUri);
                        },
                        onHide: (): void => {
                          if (!this.isHostDetailControlActive(ctrl)) {
                            return;
                          }
                          this.exportedPairingUri = '';
                          this.exportedForHostId = '';
                          this.store.triggerHapticPreset('selection');
                        }
                      })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `host_qr_act_${ctrl.renderKey}`
                  )
                } else {
                  ForEach(
                    this.qrShowBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      Button($r('app.string.settings_show_pairing_qr'), {
                        type: ButtonType.Normal,
                        stateEffect: true
                      })
                        .attributeModifier(
                          orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                        )
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .borderRadius(OrbitTokens.RADIUS_MD)
                        .accessibilityText($r('app.string.settings_show_pairing_qr'))
                        .onClick((): void => {
                          if (this.host !== null) {
                            this.generatePairingQr(this.host, ctrl);
                          }
                        })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `host_qr_${ctrl.renderKey}`
                  )
                }
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Start)
            }

            // 3. Connection
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_host_connection') })
            }

            ListItemGroup() {
              ListItem() {
                Column({ space: OrbitTokens.SPACE_SM }) {
                  Text($r('app.string.settings_host_route_mode'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

                  if (this.routeModeIndex >= 0) {
                    ForEach(
                      this.routeModeBindings,
                      (ctrl: OrbitSettingsControlBinding): void => {
                        CapsuleSegmentButtonV2({
                          items: this.routeModeItems,
                          selectedIndex: this.routeModeIndex,
                          onItemClicked: (idx: number): void => {
                            this.selectRouteMode(ctrl, idx);
                          },
                          itemFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                          itemSelectedFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                          itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                          itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                          itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                          itemMinHeight: LengthMetrics.vp(OrbitTokens.HIT_COMPACT),
                          itemPadding: {
                            top: LengthMetrics.vp(4),
                            bottom: LengthMetrics.vp(4),
                            start: LengthMetrics.vp(4),
                            end: LengthMetrics.vp(4)
                          }
                        })
                          .width('100%')
                      },
                      (ctrl: OrbitSettingsControlBinding): string => `host_route_${ctrl.renderKey}`
                    )
                  } else {
                    Text(
                      this.routeModeDraft === 'ssh_tunnel'
                        ? $r('app.string.conn_state_ssh_tunnel')
                        : formatRouteModeLabel(this.routeModeDraft)
                    )
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
              }

              ListItem() {
                Column({ space: 4 }) {
                  Text($r('app.string.settings_host_display_name'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  ForEach(
                    this.nameInputBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      TextInput({
                        placeholder: this.displayNamePlaceholder(this.host),
                        text: this.customNameDraft
                      })
                        .attributeModifier(
                          orbitInputSubhead(
                            ORBIT_COLOR.fgPrimary,
                            ORBIT_COLOR.fgMuted,
                            Color.Transparent
                          )
                        )
                        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                        .borderRadius(0)
                        .padding({ left: 2, right: 2, top: 0, bottom: 0 })
                        .width('100%')
                        .accessibilityText($r('app.string.settings_host_display_name_a11y'))
                        .onChange((v: string): void => {
                          if (!this.isHostDetailControlActive(ctrl)) {
                            return;
                          }
                          this.customNameDraft = v;
                        })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `host_in_name_${ctrl.renderKey}`
                  )
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
              }

              ListItem() {
                Column({ space: 4 }) {
                  Text($r('app.string.settings_host_direct_endpoint'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  ForEach(
                    this.directInputBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      TextInput({
                        placeholder: this.host !== null && this.host.direct_endpoints.length > 0
                          ? this.host.direct_endpoints[0]
                          : $r('app.string.settings_direct_endpoint_placeholder'),
                        text: this.directEndpointDraft
                      })
                        .attributeModifier(
                          orbitInputMono(
                            ORBIT_COLOR.fgPrimary,
                            ORBIT_COLOR.fgMuted,
                            Color.Transparent
                          )
                        )
                        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                        .borderRadius(0)
                        .padding({ left: 2, right: 2, top: 0, bottom: 0 })
                        .width('100%')
                        .accessibilityText($r('app.string.settings_host_direct_endpoint_a11y'))
                        .onChange((v: string): void => {
                          if (!this.isHostDetailControlActive(ctrl)) {
                            return;
                          }
                          this.directEndpointDraft = v;
                        })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `host_in_dir_${ctrl.renderKey}`
                  )
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
              }

              ListItem() {
                Column({ space: 4 }) {
                  Text($r('app.string.settings_host_relay_url'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  ForEach(
                    this.relayInputBindings,
                    (ctrl: OrbitSettingsControlBinding): void => {
                      TextInput({
                        placeholder: $r('app.string.settings_relay_url_placeholder'),
                        text: this.relayUrlDraft
                      })
                        .attributeModifier(
                          orbitInputMono(
                            ORBIT_COLOR.fgPrimary,
                            ORBIT_COLOR.fgMuted,
                            Color.Transparent
                          )
                        )
                        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                        .borderRadius(0)
                        .padding({ left: 2, right: 2, top: 0, bottom: 0 })
                        .width('100%')
                        .accessibilityText($r('app.string.settings_host_relay_url_a11y'))
                        .onChange((v: string): void => {
                          if (!this.isHostDetailControlActive(ctrl)) {
                            return;
                          }
                          this.relayUrlDraft = v;
                        })
                    },
                    (ctrl: OrbitSettingsControlBinding): string => `host_in_rel_${ctrl.renderKey}`
                  )
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
              }
            }
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .clip(true)
            .divider({
              strokeWidth: OrbitTokens.HAIRLINE,
              color: ORBIT_COLOR.hairline,
              startMargin: OrbitTokens.SPACE_LG,
              endMargin: OrbitTokens.SPACE_LG
            })

            ForEach(
              this.saveBindings,
              (ctrl: OrbitSettingsControlBinding): void => {
                ListItem() {
                  Button(
                    this.requiresReconnectOnSave
                      ? $r('app.string.settings_save_reconnect')
                      : $r('app.string.action_save'),
                    { type: ButtonType.Normal, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                    )
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .borderRadius(OrbitTokens.RADIUS_LG)
                    .accessibilityText(
                      this.requiresReconnectOnSave
                        ? $r('app.string.settings_save_reconnect')
                        : $r('app.string.action_save')
                    )
                    .onClick((): void => {
                      if (!this.isHostDetailControlActive(ctrl) || this.host === null || this.host.host_id !== ctrl.hostId) {
                        return;
                      }
                      dismissHarmonyKeyboard(this.getUIContext());
                      const shouldReconnect = this.requiresReconnectOnSave;
                      const savedHost = this.store.updateHostConfig(
                        ctrl.hostId,
                        this.customNameDraft,
                        this.routeModeDraft,
                        this.host.ssh_alias ?? '',
                        this.host.remote_daemon_port > 0 ? this.host.remote_daemon_port : 6868,
                        this.directEndpointDraft,
                        this.relayUrlDraft,
                        shouldReconnect
                      );
                      if (savedHost !== null) {
                        this.syncDraftsForHost(savedHost);
                      }
                    })
                }
                .margin({ top: OrbitTokens.SPACE_LG })
              },
              (ctrl: OrbitSettingsControlBinding): string => `host_save_${ctrl.renderKey}`
            )

            ForEach(
              this.removeBindings,
              (ctrl: OrbitSettingsControlBinding): void => {
                ListItem() {
                  Button($r('app.string.settings_remove_host'), { type: ButtonType.Normal, stateEffect: true })
                    .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.statusDanger, ORBIT_COLOR.listCard))
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .borderRadius(OrbitTokens.RADIUS_LG)
                    .accessibilityText($r('app.string.settings_remove_host'))
                    .onClick((): void => {
                      if (!this.isHostDetailControlActive(ctrl) || this.host === null || this.host.host_id !== ctrl.hostId) {
                        return;
                      }
                      dismissHarmonyKeyboard(this.getUIContext());
                      this.confirmRemoveHost(this.host, ctrl);
                    })
                }
                .margin({ top: OrbitTokens.SPACE_MD })
              },
              (ctrl: OrbitSettingsControlBinding): string => `host_rem_${ctrl.renderKey}`
            )
          }
          .width('100%')
          .height('100%')
          .padding({
            left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
            right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
            top: OrbitTokens.SPACE_XS,
            bottom: 0
          })
          .contentEndOffset(
            this.store.keyboardHeightVp > 0
              ? OrbitTokens.SPACE_MD
              : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
          )
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          .onWillScroll(
            (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
              if (
                (this.store.keyboardHeightVp > 0 || this.store.shellStore.isTextInputFocused) &&
                isUserInitiatedScrollSource(scrollSource) &&
                Math.abs(scrollOffset) > 1
              ) {
                dismissHarmonyKeyboard(this.getUIContext());
              }
            }
          )
          .width('100%')
          .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
          .height('100%')
        }
        .width('100%')
        .height('100%')
        .alignItems(HorizontalAlign.Center)
      }
    }
    .title(this.host !== null ? this.host.display_name : $r('app.string.settings_item_hosts'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = !this.pageVisible;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
      }
      this.ensureAutoRevalidate().setVisible(true);
    })
    .onHidden((): void => {
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.autoRevalidate?.setVisible(false);
    })
  }
}

@ComponentV2
export struct OrbitSettingsPairHostPage {
  @Event onPopBack: () => void = () => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private pairUriInput: string = '';
  @Local private visibleEpoch: number = 1;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.visibleEpoch += 1;
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
  }

  private pairControlBinding(scopeKey: string): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.store.selectedHostId.trim(),
        this.store.hostSelectionEpoch,
        0,
        this.visibleEpoch,
        scopeKey
      )
    ];
  }

  @Computed get pairScanBindings(): OrbitSettingsControlBinding[] {
    return this.pairControlBinding('pair_scan');
  }
  @Computed get pairUriBindings(): OrbitSettingsControlBinding[] {
    return this.pairControlBinding('pair_uri');
  }
  @Computed get pairSubmitBindings(): OrbitSettingsControlBinding[] {
    return this.pairControlBinding('pair_submit');
  }

  private isPairControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.store.selectedHostId.trim(),
      this.store.hostSelectionEpoch,
      0,
      binding.scopeKey
    );
  }

  private submitPairUri(ctrl: OrbitSettingsControlBinding): void {
    if (!this.isPairControlActive(ctrl)) {
      return;
    }
    if (this.pairUriInput.trim().length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.triggerHapticPreset('action');
    if (this.store.pairHost(this.pairUriInput)) {
      this.pairUriInput = '';
      this.onPopBack();
    }
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        List({ space: OrbitTokens.SPACE_MD }) {
          ForEach(
            this.pairUriBindings,
            (ctrl: OrbitSettingsControlBinding): void => {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  TextInput({
                    placeholder: $r('app.string.settings_pairing_uri_placeholder'),
                    text: this.pairUriInput
                  })
                    .attributeModifier(
                      orbitInputMono(
                        ORBIT_COLOR.fgPrimary,
                        ORBIT_COLOR.fgMuted,
                        Color.Transparent
                      )
                    )
                    .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
                    .borderRadius(0)
                    .padding({ left: 2, right: 2, top: 0, bottom: 0 })
                    .layoutWeight(1)
                    .accessibilityText($r('app.string.settings_pairing_uri_input_a11y'))
                    .onChange((val: string): void => {
                      if (!this.isPairControlActive(ctrl)) {
                        return;
                      }
                      this.pairUriInput = val;
                    })
                    .onSubmit((): void => {
                      this.submitPairUri(ctrl);
                    })

                  PasteButton({
                    icon: PasteIconStyle.LINES,
                    text: PasteDescription.PASTE,
                    buttonType: ButtonType.Capsule
                  })
                    .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
                    .height(OrbitTokens.CONTROL_PILL_SM)
                    .fontSize(OrbitTokens.FONT_META)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .iconSize(12)
                    .textIconSpace(4)
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                    .backgroundColor(ORBIT_COLOR.subtleSurface)
                    .fontColor(ORBIT_COLOR.fgPrimary)
                    .iconColor(ORBIT_COLOR.iconPrimary)
                    .onClick((_event: ClickEvent, result: PasteButtonOnClickResult): void => {
                      if (!this.isPairControlActive(ctrl)) {
                        return;
                      }
                      if (result === PasteButtonOnClickResult.SUCCESS) {
                        this.store.pasteAuthorizedPairingUri(
                          (filled: string): void => {
                            if (!this.isPairControlActive(ctrl)) {
                              return;
                            }
                            this.pairUriInput = filled;
                          },
                          (): void => {
                            if (this.isPairControlActive(ctrl)) {
                              this.pairUriInput = '';
                              this.onPopBack();
                            }
                          }
                        );
                      }
                    })
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .alignItems(VerticalAlign.Center)
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
              }
            },
            (ctrl: OrbitSettingsControlBinding): string => `pair_uri_${ctrl.renderKey}`
          )

          if (this.pairUriInput.trim().length > 0) {
            ForEach(
              this.pairSubmitBindings,
              (ctrl: OrbitSettingsControlBinding): void => {
                ListItem() {
                  Button($r('app.string.settings_pair_host_submit'), { type: ButtonType.Normal, stateEffect: true })
                    .attributeModifier(
                      orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.listCard)
                    )
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .borderRadius(OrbitTokens.RADIUS_LG)
                    .accessibilityText($r('app.string.settings_pair_host_submit'))
                    .onClick((): void => {
                      this.submitPairUri(ctrl);
                    })
                }
              },
              (ctrl: OrbitSettingsControlBinding): string => `pair_submit_${ctrl.renderKey}`
            )
          }

          ForEach(
            this.pairScanBindings,
            (ctrl: OrbitSettingsControlBinding): void => {
              ListItem() {
                Button($r('app.string.settings_scan_qr_code'), { type: ButtonType.Normal, stateEffect: true })
                  .attributeModifier(
                    orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                  )
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_LG)
                  .accessibilityText($r('app.string.settings_scan_qr_code'))
                  .onClick((): void => {
                    if (!this.isPairControlActive(ctrl)) {
                      return;
                    }
                    this.store.triggerHapticPreset('action');
                    this.store.scanQrAndPair(this.getUIContext().getHostContext(), (): void => {
                      if (this.pageMounted && this.pageVisible) {
                        this.pairUriInput = '';
                        this.onPopBack();
                      }
                    });
                  })
              }
            },
            (ctrl: OrbitSettingsControlBinding): string => `pair_scan_${ctrl.renderKey}`
          )
        }
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_XS,
          bottom: 0
        })
        .contentEndOffset(
          this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        )
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (
              (this.store.keyboardHeightVp > 0 || this.store.shellStore.isTextInputFocused) &&
              isUserInitiatedScrollSource(scrollSource) &&
              Math.abs(scrollOffset) > 1
            ) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_pair_new_host'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = !this.pageVisible;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
      }
    })
    .onHidden((): void => {
      this.pageVisible = false;
      this.visibleEpoch += 1;
    })
  }
}

@ComponentV2
export struct OrbitSettingsCloudSyncPage {
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  @Local private cloudTokenDraft: string = '';
  @Local private cloudPassphraseDraft: string = '';
  @Local private deviceLinkUriDraft: string = '';
  @Local private showDeviceLinkQr: boolean = false;
  @Local private visibleEpoch: number = 1;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private syncPollIntervalMs(): number {
    return this.store.cloudSyncStatus?.state === 'syncing' ? 3000 : 15000;
  }

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: 'settings_cloud_sync',
        focusCooldownMs: 6000,
        pollIntervalMs: this.syncPollIntervalMs(),
        onRevalidate: async (): Promise<void> => {
          this.store.refreshCloudSyncStatus();
          await this.store.revalidateFleetAsync(false);
          this.autoRevalidate?.update({
            pollIntervalMs: this.syncPollIntervalMs()
          });
        }
      });
    }
    return this.autoRevalidate;
  }

  @Monitor('store.cloudSyncStatus')
  onCloudSyncStatusChanged(_mon: IMonitor): void {
    this.autoRevalidate?.update({
      pollIntervalMs: this.syncPollIntervalMs()
    });
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.visibleEpoch += 1;
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
  }

  private syncControlBinding(scopeKey: string): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.store.selectedHostId.trim(),
        this.store.hostSelectionEpoch,
        0,
        this.visibleEpoch,
        scopeKey
      )
    ];
  }

  @Computed get syncReadyToggleBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_ready_toggles');
  }
  @Computed get syncDeviceLinkBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_device_link');
  }
  @Computed get syncGhFlowBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_gh_flow');
  }
  @Computed get syncPatBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_pat');
  }
  @Computed get syncUnlockBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_unlock');
  }
  @Computed get syncNowBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_now');
  }
  @Computed get syncQrBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_qr');
  }
  @Computed get syncDisconnectBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_disconnect');
  }

  @Computed get isAutoSyncEnabled(): boolean {
    return this.store.cloudSyncStatus !== null && this.store.cloudSyncStatus.auto_sync_enabled;
  }

  @Computed get isInstantUnlockEnabled(): boolean {
    return (
      this.store.cloudSyncStatus !== null &&
      this.store.cloudSyncStatus.instant_unlock_enabled !== false
    );
  }

  private isSyncControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.store.selectedHostId.trim(),
      this.store.hostSelectionEpoch,
      0,
      binding.scopeKey
    );
  }

  private cloudSyncStatusResource(): Resource {
    const st = this.store.cloudSyncStatus;
    if (st === null || st.state === 'signed_out') {
      return $r('app.string.settings_sync_not_connected');
    }
    if (st.state === 'locked') {
      return $r('app.string.settings_sync_locked');
    }
    if (st.state === 'syncing') {
      return $r('app.string.settings_sync_syncing');
    }
    if (st.state === 'error') {
      return $r('app.string.settings_sync_error');
    }
    return $r('app.string.settings_sync_connected');
  }

  private confirmDisconnectCloudSync(binding: OrbitSettingsControlBinding): void {
    if (!this.isSyncControlActive(binding)) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: $r('app.string.settings_sync_disconnect_title'),
      message: $r('app.string.settings_sync_disconnect_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: $r('app.string.settings_sync_disconnect_confirm'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          if (!this.isSyncControlActive(binding)) {
            return;
          }
          this.store.triggerHapticPreset('warning');
          this.store.cloudSyncDisconnect(false);
        }
      }
    });
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        List({ space: 0 }) {
          ListItemGroup() {
            ListItem() {
              Row({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.settings_sync_status_label'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .flexShrink(0)
                Text(this.cloudSyncStatusResource())
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .textAlign(TextAlign.End)
                  .layoutWeight(1)
              }
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .padding({
                left: OrbitTokens.SPACE_LG,
                right: OrbitTokens.SPACE_LG,
                top: OrbitTokens.SPACE_SM,
                bottom: OrbitTokens.SPACE_SM
              })
              .alignItems(VerticalAlign.Center)
              .accessibilityGroup(true)
            }

            if (this.store.cloudSyncStatus !== null && this.store.cloudSyncStatus.state === 'ready') {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text($r('app.string.settings_sync_fleet_label'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .flexShrink(0)
                  Text(
                    $r(
                      'app.string.settings_sync_fleet_counts',
                      this.store.cloudSyncStatus.synced_host_count,
                      this.store.cloudSyncStatus.synced_project_count
                    )
                  )
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                    .fontFeature('"tnum" 1')
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .textAlign(TextAlign.End)
                    .layoutWeight(1)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .alignItems(VerticalAlign.Center)
                .accessibilityGroup(true)
              }

              ForEach(
                this.syncReadyToggleBindings,
                (ctrl: OrbitSettingsControlBinding): void => {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text($r('app.string.settings_sync_auto_sync'))
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .layoutWeight(1)
                      Toggle({
                        type: ToggleType.Switch,
                        isOn: this.isAutoSyncEnabled
                      })
                        .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                        .switchPointColor(orbitSwitchPointColor(this.isAutoSyncEnabled))
                        .accessibilityText($r('app.string.settings_sync_auto_sync'))
                        .onChange((isOn: boolean): void => {
                          if (!this.isSyncControlActive(ctrl)) {
                            return;
                          }
                          if (isOn !== this.isAutoSyncEnabled) {
                            this.store.cloudSyncSetAutoSync(isOn);
                          }
                        })
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .alignItems(VerticalAlign.Center)
                  }
                },
                (ctrl: OrbitSettingsControlBinding): string => `sync_rt_auto_${ctrl.renderKey}`
              )

              ForEach(
                this.syncReadyToggleBindings,
                (ctrl: OrbitSettingsControlBinding): void => {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text($r('app.string.sync_zero_passphrase'))
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .layoutWeight(1)
                      Toggle({
                        type: ToggleType.Switch,
                        isOn: this.isInstantUnlockEnabled
                      })
                        .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                        .switchPointColor(orbitSwitchPointColor(this.isInstantUnlockEnabled))
                        .accessibilityText($r('app.string.sync_zero_passphrase'))
                        .onChange((isOn: boolean): void => {
                          if (!this.isSyncControlActive(ctrl)) {
                            return;
                          }
                          if (isOn !== this.isInstantUnlockEnabled) {
                            this.store.setCloudSyncManualPassphraseMode(!isOn);
                          }
                        })
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .alignItems(VerticalAlign.Center)
                  }
                },
                (ctrl: OrbitSettingsControlBinding): string => `sync_rt_unlock_${ctrl.renderKey}`
              )
            }

            if (
              this.store.cloudSyncStatus !== null &&
              this.store.cloudSyncStatus.last_error !== null &&
              this.store.cloudSyncStatus.last_error.length > 0
            ) {
              ListItem() {
                Text(this.store.cloudSyncStatus.last_error)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
              }
            }
          }
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .clip(true)
          .divider({
            strokeWidth: OrbitTokens.HAIRLINE,
            color: ORBIT_COLOR.hairline,
            startMargin: OrbitTokens.SPACE_LG,
            endMargin: OrbitTokens.SPACE_LG
          })

          if (this.store.cloudSyncStatus === null || this.store.cloudSyncStatus.state === 'signed_out') {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.sync_device_link_qr'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                Text($r('app.string.settings_sync_device_link_desc'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

                ForEach(
                  this.syncDeviceLinkBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        TextInput({
                          placeholder: $r('app.string.settings_sync_link_uri_placeholder'),
                          text: this.deviceLinkUriDraft
                        })
                          .attributeModifier(
                            orbitInputMono(
                              ORBIT_COLOR.fgPrimary,
                              ORBIT_COLOR.fgMuted,
                              ORBIT_COLOR.subtleSurface
                            )
                          )
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                          .borderRadius(OrbitTokens.RADIUS_MD)
                          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                          .layoutWeight(1)
                          .accessibilityText($r('app.string.settings_sync_link_uri_input_a11y'))
                          .onChange((val: string): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            this.deviceLinkUriDraft = val;
                          })

                        Button($r('app.string.action_confirm'), {
                          type: ButtonType.Capsule,
                          controlSize: ControlSize.SMALL,
                          stateEffect: true
                        })
                          .attributeModifier(
                            orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                          )
                          .labelStyle({
                            maxLines: 1,
                            overflow: TextOverflow.Ellipsis,
                            font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                          })
                          .controlSize(ControlSize.SMALL)
                          .fontSize(OrbitTokens.FONT_META)
                          .height(OrbitTokens.CONTROL_PILL_SM)
                          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                          .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
                          .flexShrink(0)
                          .enabled(!this.store.cloudSyncBusy && this.deviceLinkUriDraft.trim().length > 0)
                          .accessibilityText($r('app.string.action_confirm'))
                          .onClick((): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            dismissHarmonyKeyboard(this.getUIContext());
                            const uriVal = this.deviceLinkUriDraft;
                            this.store.importCloudSyncDeviceLinkUri(uriVal).then((ok: boolean): void => {
                              if (ok && this.isSyncControlActive(ctrl)) {
                                this.deviceLinkUriDraft = '';
                              }
                            }).catch((_err: Object): void => {});
                          })
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)

                      Button($r('app.string.sync_scan_device_link'), { type: ButtonType.Normal, stateEffect: true })
                        .attributeModifier(
                          orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                        )
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .borderRadius(OrbitTokens.RADIUS_MD)
                        .enabled(!this.store.cloudSyncBusy)
                        .accessibilityText($r('app.string.sync_scan_device_link'))
                        .onClick((): void => {
                          if (!this.isSyncControlActive(ctrl)) {
                            return;
                          }
                          this.store.scanDeviceLinkQr(this.getUIContext().getHostContext());
                        })
                    }
                    .width('100%')
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `sync_dl_${ctrl.renderKey}`
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Start)
            }

            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.sync_github_device_flow'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

                ForEach(
                  this.syncGhFlowBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      if (this.store.githubDeviceFlow !== null) {
                        Text(this.store.githubDeviceFlow.user_code)
                          .attributeModifier(orbitTextMono(ORBIT_COLOR.accentPrimary, FontWeight.Bold))
                          .fontFeature('"tnum" 1')
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        Text(this.store.githubDeviceFlow.verification_uri)
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .copyOption(CopyOptions.LocalDevice)
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Button($r('app.string.action_copy'), {
                            type: ButtonType.Capsule,
                            controlSize: ControlSize.SMALL,
                            stateEffect: true
                          })
                            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
                            .labelStyle({
                              maxLines: 1,
                              overflow: TextOverflow.Ellipsis,
                              font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                            })
                            .controlSize(ControlSize.SMALL)
                            .fontSize(OrbitTokens.FONT_META)
                            .height(OrbitTokens.CONTROL_PILL_SM)
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                            .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
                            .layoutWeight(1)
                            .accessibilityText($r('app.string.action_copy'))
                            .onClick((): void => {
                              if (!this.isSyncControlActive(ctrl)) {
                                return;
                              }
                              this.store.copyToClipboard(this.store.githubDeviceFlow?.user_code ?? '');
                            })
                          Button($r('app.string.settings_sync_verify_signin'), {
                            type: ButtonType.Capsule,
                            controlSize: ControlSize.SMALL,
                            stateEffect: true
                          })
                            .attributeModifier(
                              orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                            )
                            .labelStyle({
                              maxLines: 1,
                              overflow: TextOverflow.Ellipsis,
                              font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                            })
                            .controlSize(ControlSize.SMALL)
                            .fontSize(OrbitTokens.FONT_META)
                            .height(OrbitTokens.CONTROL_PILL_SM)
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                            .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
                            .layoutWeight(1)
                            .accessibilityText($r('app.string.settings_sync_verify_signin'))
                            .onClick((): void => {
                              if (!this.isSyncControlActive(ctrl)) {
                                return;
                              }
                              this.store.pollGithubDeviceFlow();
                            })
                        }
                        .width('100%')
                      } else {
                        Button($r('app.string.sync_github_device_flow'), { type: ButtonType.Normal, stateEffect: true })
                          .attributeModifier(
                            orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                          )
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                          .borderRadius(OrbitTokens.RADIUS_MD)
                          .enabled(!this.store.cloudSyncBusy)
                          .accessibilityText($r('app.string.sync_github_device_flow'))
                          .onClick((): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            this.store.startGithubDeviceFlow();
                          })
                      }
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `sync_gh_${ctrl.renderKey}`
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Start)
            }

            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.settings_sync_pat_title'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                Text($r('app.string.settings_sync_pat_desc'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

                ForEach(
                  this.syncPatBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      TextInput({
                        placeholder: $r('app.string.settings_sync_pat_placeholder'),
                        text: this.cloudTokenDraft
                      })
                        .type(InputType.Password)
                        .attributeModifier(
                          orbitInputMono(
                            ORBIT_COLOR.fgPrimary,
                            ORBIT_COLOR.fgMuted,
                            ORBIT_COLOR.subtleSurface
                          )
                        )
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .borderRadius(OrbitTokens.RADIUS_MD)
                        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                        .width('100%')
                        .accessibilityText($r('app.string.settings_sync_pat_input_a11y'))
                        .onChange((val: string): void => {
                          if (!this.isSyncControlActive(ctrl)) {
                            return;
                          }
                          this.cloudTokenDraft = val;
                        })

                      Button(
                        this.store.cloudSyncBusy
                          ? $r('app.string.common_connecting')
                          : $r('app.string.settings_sync_connect_github'),
                        { type: ButtonType.Normal, stateEffect: true }
                      )
                        .attributeModifier(
                          orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                        )
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .borderRadius(OrbitTokens.RADIUS_MD)
                        .enabled(!this.store.cloudSyncBusy && this.cloudTokenDraft.trim().length > 0)
                        .accessibilityText($r('app.string.settings_sync_connect_github'))
                        .onClick((): void => {
                          if (!this.isSyncControlActive(ctrl)) {
                            return;
                          }
                          dismissHarmonyKeyboard(this.getUIContext());
                          const tokenVal = this.cloudTokenDraft;
                          this.store.cloudSyncLoginWithToken(tokenVal).then((ok: boolean): void => {
                            if (ok && this.isSyncControlActive(ctrl)) {
                              this.cloudTokenDraft = '';
                            }
                          }).catch((_err: Object): void => {});
                        })
                    }
                    .width('100%')
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `sync_pat_${ctrl.renderKey}`
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Start)
            }
          } else if (this.store.cloudSyncStatus.state === 'locked') {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                ForEach(
                  this.syncUnlockBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Text($r('app.string.settings_sync_passphrase_title'))
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .layoutWeight(1)
                        Button($r('app.string.settings_sync_generate'), {
                          type: ButtonType.Capsule,
                          controlSize: ControlSize.SMALL,
                          stateEffect: true
                        })
                          .attributeModifier(
                            orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                          )
                          .labelStyle({
                            maxLines: 1,
                            overflow: TextOverflow.Ellipsis,
                            font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                          })
                          .controlSize(ControlSize.SMALL)
                          .fontSize(OrbitTokens.FONT_META)
                          .height(OrbitTokens.CONTROL_PILL_SM)
                          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                          .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
                          .flexShrink(0)
                          .accessibilityText($r('app.string.settings_sync_generate'))
                          .onClick((): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            const generated = this.store.generateCloudSyncPassphrase();
                            if (generated.length > 0 && this.isSyncControlActive(ctrl)) {
                              this.cloudPassphraseDraft = generated;
                              this.store.copyToClipboard(generated);
                            }
                          })
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)

                      TextInput({
                        placeholder: $r('app.string.settings_sync_passphrase_placeholder'),
                        text: this.cloudPassphraseDraft
                      })
                        .type(InputType.Password)
                        .attributeModifier(
                          orbitInputMono(
                            ORBIT_COLOR.fgPrimary,
                            ORBIT_COLOR.fgMuted,
                            ORBIT_COLOR.subtleSurface
                          )
                        )
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .borderRadius(OrbitTokens.RADIUS_MD)
                        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                        .width('100%')
                        .accessibilityText($r('app.string.settings_sync_passphrase_input_a11y'))
                        .onChange((val: string): void => {
                          if (!this.isSyncControlActive(ctrl)) {
                            return;
                          }
                          this.cloudPassphraseDraft = val;
                        })

                      Button(
                        this.store.cloudSyncBusy
                          ? $r('app.string.settings_sync_unlocking')
                          : $r('app.string.settings_sync_unlock'),
                        { type: ButtonType.Normal, stateEffect: true }
                      )
                        .attributeModifier(
                          orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                        )
                        .width('100%')
                        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                        .borderRadius(OrbitTokens.RADIUS_MD)
                        .enabled(!this.store.cloudSyncBusy && this.cloudPassphraseDraft.trim().length > 0)
                        .accessibilityText($r('app.string.settings_sync_unlock'))
                        .onClick((): void => {
                          if (!this.isSyncControlActive(ctrl)) {
                            return;
                          }
                          dismissHarmonyKeyboard(this.getUIContext());
                          const passVal = this.cloudPassphraseDraft;
                          this.store.cloudSyncUnlockWithPassphrase(passVal).then((ok: boolean): void => {
                            if (ok && this.isSyncControlActive(ctrl)) {
                              this.cloudPassphraseDraft = '';
                            }
                          }).catch((_err: Object): void => {});
                        })
                    }
                    .width('100%')
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `sync_unlk_${ctrl.renderKey}`
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Start)
            }
          } else {
            ForEach(
              this.syncNowBindings,
              (ctrl: OrbitSettingsControlBinding): void => {
                ListItem() {
                  Button(
                    this.store.cloudSyncBusy
                      ? $r('app.string.settings_sync_syncing')
                      : $r('app.string.settings_sync_now'),
                    { type: ButtonType.Normal, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                    )
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .borderRadius(OrbitTokens.RADIUS_LG)
                    .enabled(!this.store.cloudSyncBusy)
                    .accessibilityText($r('app.string.settings_sync_now'))
                    .onClick((): void => {
                      if (!this.isSyncControlActive(ctrl)) {
                        return;
                      }
                      this.store.cloudSyncNow();
                    })
                }
              },
              (ctrl: OrbitSettingsControlBinding): string => `sync_now_${ctrl.renderKey}`
            )

            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.sync_device_link_qr'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                Text($r('app.string.settings_sync_export_qr_desc'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

                ForEach(
                  this.syncQrBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      if (this.showDeviceLinkQr && this.store.deviceLinkUri.length > 0) {
                        OrbitSettingsQrCard({
                          qrContent: this.store.deviceLinkUri,
                          qrAccessibilityLabel: $r('app.string.sync_device_link_qr'),
                          copyLabel: $r('app.string.action_copy'),
                          hideLabel: $r('app.string.common_hide'),
                          onCopy: (): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            this.store.copyToClipboard(this.store.deviceLinkUri);
                          },
                          onHide: (): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            this.showDeviceLinkQr = false;
                            this.store.triggerHapticPreset('selection');
                          }
                        })
                      } else {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Button($r('app.string.sync_export_qr'), {
                            type: ButtonType.Capsule,
                            controlSize: ControlSize.SMALL,
                            stateEffect: true
                          })
                            .attributeModifier(
                              orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                            )
                            .labelStyle({
                              maxLines: 1,
                              overflow: TextOverflow.Ellipsis,
                              font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                            })
                            .controlSize(ControlSize.SMALL)
                            .fontSize(OrbitTokens.FONT_META)
                            .height(OrbitTokens.CONTROL_PILL_SM)
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                            .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
                            .layoutWeight(1)
                            .accessibilityText($r('app.string.sync_export_qr'))
                            .onClick((): void => {
                              if (!this.isSyncControlActive(ctrl)) {
                                return;
                              }
                              const uri = this.store.exportCloudSyncDeviceLinkUri();
                              if (uri.length > 0 && this.isSyncControlActive(ctrl)) {
                                this.showDeviceLinkQr = true;
                              }
                            })
                          Button($r('app.string.sync_scan_device_link'), {
                            type: ButtonType.Capsule,
                            controlSize: ControlSize.SMALL,
                            stateEffect: true
                          })
                            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
                            .labelStyle({
                              maxLines: 1,
                              overflow: TextOverflow.Ellipsis,
                              font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                            })
                            .controlSize(ControlSize.SMALL)
                            .fontSize(OrbitTokens.FONT_META)
                            .height(OrbitTokens.CONTROL_PILL_SM)
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                            .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
                            .layoutWeight(1)
                            .accessibilityText($r('app.string.sync_scan_device_link'))
                            .onClick((): void => {
                              if (!this.isSyncControlActive(ctrl)) {
                                return;
                              }
                              this.store.scanDeviceLinkQr(this.getUIContext().getHostContext());
                            })
                        }
                        .width('100%')
                      }
                    }
                    .width('100%')
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `sync_qr_${ctrl.renderKey}`
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Start)
            }
          }

          if (this.store.cloudSyncStatus !== null && this.store.cloudSyncStatus.state !== 'signed_out') {
            ForEach(
              this.syncDisconnectBindings,
              (ctrl: OrbitSettingsControlBinding): void => {
                ListItem() {
                  Button($r('app.string.settings_sync_disconnect'), { type: ButtonType.Normal, stateEffect: true })
                    .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.statusDanger, ORBIT_COLOR.listCard))
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .borderRadius(OrbitTokens.RADIUS_LG)
                    .accessibilityText($r('app.string.settings_sync_disconnect'))
                    .onClick((): void => {
                      this.confirmDisconnectCloudSync(ctrl);
                    })
                }
              },
              (ctrl: OrbitSettingsControlBinding): string => `sync_disc_${ctrl.renderKey}`
            )
          }
        }
        .width('100%')
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_XS,
          bottom: 0
        })
        .contentEndOffset(
          this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        )
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (
              (this.store.keyboardHeightVp > 0 || this.store.shellStore.isTextInputFocused) &&
              isUserInitiatedScrollSource(scrollSource) &&
              Math.abs(scrollOffset) > 1
            ) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_cloud_sync'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = !this.pageVisible;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
      }
      this.ensureAutoRevalidate().setVisible(true);
    })
    .onHidden((): void => {
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.autoRevalidate?.setVisible(false);
    })
  }
}
