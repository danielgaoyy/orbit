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

import {
  HOST_ICON_SLOT_VP,
  HOST_ROW_DIVIDER_START_VP,
  HostsRowBinding,
  OrbitSettingsHostRow,
  OrbitSettingsQrCard,
  SETTINGS_QR_SIZE_VP,
  connectionStateResource
} from './OrbitSettingsFleetShared';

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
        focusCooldownMs: 10_000,
        pollIntervalMs: 20_000,
        maxPollTicks: 10,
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

