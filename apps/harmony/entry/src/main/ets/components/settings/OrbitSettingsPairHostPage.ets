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

          ListItem() {
            Text($r('app.string.settings_pair_cli_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .lineHeight(OrbitTokens.LINE_HEIGHT_META)
              .width('100%')
              .padding({
                left: OrbitTokens.SPACE_XS,
                right: OrbitTokens.SPACE_XS,
                top: OrbitTokens.SPACE_XS
              })
          }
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

