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


export const HOST_ICON_SLOT_VP: number = 20;
export const HOST_ROW_DIVIDER_START_VP: number =
  OrbitTokens.SPACE_LG + HOST_ICON_SLOT_VP + OrbitTokens.SPACE_MD;
export const SETTINGS_QR_SIZE_VP: number = 192;

export interface HostsRowBinding {
  host: HostCardDto;
  control: OrbitSettingsControlBinding;
}

@ComponentV2
export struct OrbitSettingsHostRow {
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
export struct OrbitSettingsQrCard {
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

export function connectionStateResource(state: string, viaSsh: boolean): Resource {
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

