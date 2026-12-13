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
        focusCooldownMs: 10_000,
        pollIntervalMs: 20_000,
        maxPollTicks: 10,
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

