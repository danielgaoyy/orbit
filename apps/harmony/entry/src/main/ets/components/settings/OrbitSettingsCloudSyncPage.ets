import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { openExternalWebUrl } from '../../model/OrbitDeviceBridge';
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
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitDisclosureChevron,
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
export struct OrbitSettingsCloudSyncPage {
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  @Local private serverUrlDraft: string = '';
  @Local private cloudPassphraseDraft: string = '';
  @Local private editingManualPassphrase: boolean = false;
  @Local private deviceLinkUriDraft: string = '';
  @Local private showDeviceLinkQr: boolean = false;
  @Local private showServerUrlConfig: boolean = false;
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
        focusCooldownMs: 10_000,
        pollIntervalMs: this.syncPollIntervalMs(),
        maxPollTicks: 10,
        shouldSkip: (): boolean =>
          !this.pageMounted ||
          !this.pageVisible ||
          this.store.cloudSyncBusy ||
          this.store.cloudSyncStatus === null ||
          this.store.cloudSyncStatus.state === 'signed_out',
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
    if (
      this.serverUrlDraft.length === 0 &&
      this.store.cloudSyncStatus !== null &&
      this.store.cloudSyncStatus.server_url_override !== null
    ) {
      this.serverUrlDraft = this.store.cloudSyncStatus.server_url_override;
    }
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
    this.cloudPassphraseDraft = '';
    this.editingManualPassphrase = false;
    this.deviceLinkUriDraft = '';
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
  @Computed get syncAuthFlowBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_auth_flow');
  }
  @Computed get syncServerUrlBindings(): OrbitSettingsControlBinding[] {
    return this.syncControlBinding('sync_server_url');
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

  @Builder
  cloudPassphraseForm(ctrl: OrbitSettingsControlBinding, enrolling: boolean) {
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
          : (enrolling ? $r('app.string.sync_manual_passphrase') : $r('app.string.settings_sync_unlock')),
        { type: ButtonType.Normal, stateEffect: true }
      )
        .attributeModifier(
          orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
        )
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .enabled(!this.store.cloudSyncBusy && this.cloudPassphraseDraft.trim().length > 0)
        .onClick((): void => {
          if (!this.isSyncControlActive(ctrl)) {
            return;
          }
          dismissHarmonyKeyboard(this.getUIContext());
          const passVal = this.cloudPassphraseDraft;
          const submit = enrolling
            ? this.store.setCloudSyncUnlockMode(passVal)
            : this.store.cloudSyncUnlockWithPassphrase(passVal);
          submit.then((ok: boolean): void => {
            if (ok && this.isSyncControlActive(ctrl)) {
              this.cloudPassphraseDraft = '';
              this.editingManualPassphrase = false;
            }
          }).catch((_err: Object): void => {});
        })
      if (enrolling) {
        Button($r('app.string.common_cancel'))
          .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface))
          .enabled(!this.store.cloudSyncBusy)
          .onClick((): void => {
            this.cloudPassphraseDraft = '';
            this.editingManualPassphrase = false;
          })
      }
    }
    .width('100%')
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        List({ space: OrbitTokens.SPACE_MD }) {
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
                        isOn: this.isInstantUnlockEnabled && !this.editingManualPassphrase
                      })
                        .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                        .switchPointColor(orbitSwitchPointColor(this.isInstantUnlockEnabled && !this.editingManualPassphrase))
                        .enabled(!this.store.cloudSyncBusy && !this.editingManualPassphrase)
                        .accessibilityText($r('app.string.sync_zero_passphrase'))
                        .onChange((isOn: boolean): void => {
                          if (!this.isSyncControlActive(ctrl)) {
                            return;
                          }
                          if (isOn !== this.isInstantUnlockEnabled) {
                            if (isOn) {
                              void this.store.setCloudSyncUnlockMode(null);
                            } else {
                              this.editingManualPassphrase = true;
                            }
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

            if (this.editingManualPassphrase && this.isInstantUnlockEnabled) {
              ForEach(
                this.syncUnlockBindings,
                (ctrl: OrbitSettingsControlBinding): void => {
                  ListItem() {
                    Column() {
                      this.cloudPassphraseForm(ctrl, true)
                    }
                    .padding(OrbitTokens.SPACE_LG)
                  }
                },
                (ctrl: OrbitSettingsControlBinding): string => 'sync_manual_' + ctrl.renderKey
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
                Text($r('app.string.sync_cloud_account_title'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

                ForEach(
                  this.syncAuthFlowBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      if (this.store.cloudAuthFlow !== null) {
                        Text($r('app.string.settings_sync_waiting_browser'))
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Button($r('app.string.settings_sync_reopen_browser'), {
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
                            .accessibilityText($r('app.string.settings_sync_reopen_browser'))
                            .onClick((): void => {
                              if (!this.isSyncControlActive(ctrl)) {
                                return;
                              }
                              const url = this.store.cloudAuthFlow?.authorize_url ?? '';
                              if (url.length > 0) {
                                openExternalWebUrl(this.getUIContext().getHostContext(), url);
                              }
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
                              const overrideUrl = this.serverUrlDraft.trim().length > 0
                                ? this.serverUrlDraft.trim()
                                : null;
                              void this.store.pollCloudAuthFlow(overrideUrl);
                            })
                        }
                        .width('100%')
                        Button($r('app.string.action_cancel'), {
                          type: ButtonType.Normal,
                          stateEffect: true
                        })
                          .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgMuted, Color.Transparent))
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                          .accessibilityText($r('app.string.action_cancel'))
                          .onClick((): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            this.store.cancelCloudAuthFlow();
                          })
                      } else {
                        if (this.store.cloudSyncStatus === null || !this.store.cloudSyncStatus.server_configured) {
                          TextInput({
                            placeholder: $r('app.string.settings_sync_server_url_placeholder'),
                            text: this.serverUrlDraft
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
                            .accessibilityText($r('app.string.settings_sync_server_url_input_a11y'))
                            .onChange((val: string): void => {
                              if (!this.isSyncControlActive(ctrl)) {
                                return;
                              }
                              this.serverUrlDraft = val;
                            })
                        }
                        Button($r('app.string.sync_github_device_flow'), { type: ButtonType.Normal, stateEffect: true })
                          .attributeModifier(
                            orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                          )
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                          .borderRadius(OrbitTokens.RADIUS_MD)
                          .enabled(
                            !this.store.cloudSyncBusy &&
                            ((this.store.cloudSyncStatus !== null && this.store.cloudSyncStatus.server_configured) ||
                              this.serverUrlDraft.trim().length > 0)
                          )
                          .accessibilityText($r('app.string.sync_github_device_flow'))
                          .onClick((): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            dismissHarmonyKeyboard(this.getUIContext());
                            const overrideUrl = this.serverUrlDraft.trim().length > 0
                              ? this.serverUrlDraft.trim()
                              : null;
                            this.store.startCloudAuthFlow('github', overrideUrl).then((started): void => {
                              if (started !== null && this.isSyncControlActive(ctrl)) {
                                openExternalWebUrl(
                                  this.getUIContext().getHostContext(),
                                  started.authorize_url
                                );
                              }
                            }).catch((_err: Object): void => {});
                          })
                        Button($r('app.string.sync_google_signin'), { type: ButtonType.Normal, stateEffect: true })
                          .attributeModifier(
                            orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                          )
                          .width('100%')
                          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                          .borderRadius(OrbitTokens.RADIUS_MD)
                          .enabled(
                            !this.store.cloudSyncBusy &&
                            ((this.store.cloudSyncStatus !== null && this.store.cloudSyncStatus.server_configured) ||
                              this.serverUrlDraft.trim().length > 0)
                          )
                          .accessibilityText($r('app.string.sync_google_signin'))
                          .onClick((): void => {
                            if (!this.isSyncControlActive(ctrl)) {
                              return;
                            }
                            dismissHarmonyKeyboard(this.getUIContext());
                            const overrideUrl = this.serverUrlDraft.trim().length > 0
                              ? this.serverUrlDraft.trim()
                              : null;
                            this.store.startCloudAuthFlow('google', overrideUrl).then((started): void => {
                              if (started !== null && this.isSyncControlActive(ctrl)) {
                                openExternalWebUrl(
                                  this.getUIContext().getHostContext(),
                                  started.authorize_url
                                );
                              }
                            }).catch((_err: Object): void => {});
                          })
                      }
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
                  },
                  (ctrl: OrbitSettingsControlBinding): string => `sync_auth_${ctrl.renderKey}`
                )
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Start)
            }

            if (this.store.cloudSyncStatus !== null && this.store.cloudSyncStatus.server_configured) {
              ListItem() {
                Column({ space: 0 }) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Text($r('app.string.settings_sync_server_url_title'))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)

                    OrbitDisclosureChevron({
                      expanded: this.showServerUrlConfig,
                      iconSize: 12,
                      slotSize: 18,
                      iconColor: ORBIT_COLOR.fgMuted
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
                  .focusable(true)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilityStateDescription(
                    this.showServerUrlConfig
                      ? $r('app.string.a11y_state_expanded')
                      : $r('app.string.a11y_state_collapsed')
                  )
                  .onClick((): void => {
                    OrbitTheme.animateDisclosure(
                      this.getUIContext(),
                      this.store.shellStore.reducedMotion,
                      (): void => {
                        this.showServerUrlConfig = !this.showServerUrlConfig;
                      }
                    );
                    this.store.triggerHapticPreset('selection');
                  })

                  if (this.showServerUrlConfig) {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      Divider()
                        .strokeWidth(OrbitTokens.HAIRLINE)
                        .color(ORBIT_COLOR.hairline)
                        .margin({ bottom: OrbitTokens.SPACE_XS })

                      Text($r('app.string.settings_sync_server_url_desc'))
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

                      ForEach(
                        this.syncServerUrlBindings,
                        (ctrl: OrbitSettingsControlBinding): void => {
                          Column({ space: OrbitTokens.SPACE_SM }) {
                            TextInput({
                              placeholder: $r('app.string.settings_sync_server_url_placeholder'),
                              text: this.serverUrlDraft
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
                              .accessibilityText($r('app.string.settings_sync_server_url_input_a11y'))
                              .onChange((val: string): void => {
                                if (!this.isSyncControlActive(ctrl)) {
                                  return;
                                }
                                this.serverUrlDraft = val;
                              })

                            Button($r('app.string.action_confirm'), { type: ButtonType.Normal, stateEffect: true })
                              .attributeModifier(
                                orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                              )
                              .width('100%')
                              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                              .borderRadius(OrbitTokens.RADIUS_MD)
                              .enabled(!this.store.cloudSyncBusy)
                              .accessibilityText($r('app.string.action_confirm'))
                              .onClick((): void => {
                                if (!this.isSyncControlActive(ctrl)) {
                                  return;
                                }
                                dismissHarmonyKeyboard(this.getUIContext());
                                const nextUrl = this.serverUrlDraft.trim().length > 0
                                  ? this.serverUrlDraft.trim()
                                  : null;
                                if (this.store.cloudSyncSetServerUrl(nextUrl)) {
                                  this.showServerUrlConfig = false;
                                }
                              })
                          }
                          .width('100%')
                        },
                        (ctrl: OrbitSettingsControlBinding): string => `sync_srv_${ctrl.renderKey}`
                      )
                    }
                    .width('100%')
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: 0,
                      bottom: OrbitTokens.SPACE_LG
                    })
                    .alignItems(HorizontalAlign.Start)
                    .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
                  }
                }
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .clip(true)
                .alignItems(HorizontalAlign.Start)
              }
            }
          } else if (this.store.cloudSyncStatus.state === 'locked') {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                ForEach(
                  this.syncUnlockBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    this.cloudPassphraseForm(ctrl, false)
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
      this.editingManualPassphrase = false;
      this.cloudPassphraseDraft = '';
    })
  }
}
