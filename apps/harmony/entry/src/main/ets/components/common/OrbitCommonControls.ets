import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { HostCardDto } from '../../model/OrbitTypes';
import { orbitLogWarn } from '../../model/OrbitLogger';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitTokens,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSheetTitle,
  orbitTextSubhead
} from '../../theme/OrbitTokens';

export function dismissHarmonyKeyboard(uiContext: UIContext): void {
  try {
    uiContext.getFocusController().clearFocus();
  } catch (err) {
    orbitLogWarn('OrbitUI', 'Failed to clear focus', err as Object);
  }
}

export function isUserInitiatedScrollSource(source: ScrollSource): boolean {
  return source === ScrollSource.DRAG || source === ScrollSource.SCROLL_BAR;
}

export function resolveHostStatusColor(host: HostCardDto | null, store: OrbitHarmonyStore): ResourceColor {
  if (host === null) {
    return store.palette.fgMuted;
  }
  if (host.connection_state === 'online_direct') {
    return store.palette.statusDirect;
  }
  if (host.connection_state === 'online_relay') {
    return store.palette.statusRelay;
  }
  if (
    host.connection_state === 'connecting_direct' ||
    host.connection_state === 'connecting_relay'
  ) {
    return store.palette.statusWarning;
  }
  return store.palette.statusDanger;
}

export function resolveSelectedHost(store: OrbitHarmonyStore): HostCardDto | null {
  if (store.currentHostDetail !== null) {
    return store.currentHostDetail.host;
  }
  for (let i = 0; i < store.hosts.length; i++) {
    if (store.hosts[i].host_id === store.selectedHostId) {
      return store.hosts[i];
    }
  }
  return null;
}

@ComponentV2
export struct OrbitSectionHeader {
  @Param @Require title: ResourceStr;
  @Param isFirst: boolean = false;
  @BuilderParam trailing?: () => void;

  private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Text(this.title)
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      if (this.trailing !== undefined) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          this.trailing()
        }
        .flexShrink(0)
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_XS,
      right: OrbitTokens.SPACE_XS,
      top: this.isFirst ? OrbitTokens.SPACE_SM : OrbitTokens.SPACE_SECTION,
      bottom: OrbitTokens.SPACE_SM
    })
    .alignItems(VerticalAlign.Center)
  }
}

@ComponentV2
export struct OrbitIcon {
  @Param @Require icon: Resource;
  @Param iconSize: number = 16;
  @Param iconColor: ResourceColor = $r('app.color.icon_primary');
  @Param iconOpacity: number = 1;

  build() {
    Image(this.icon)
      .width(this.iconSize)
      .height(this.iconSize)
      .objectFit(ImageFit.Contain)
      .fillColor(this.iconColor)
      .opacity(this.iconOpacity)
      .draggable(false)
      .flexShrink(0)
  }
}

export type OrbitSpinnerTone = 'muted' | 'secondary' | 'primary' | 'onAccent' | 'warning';

/**
 * Desktop-parity orbital comet spinner (`apps/desktop/src/components/ui/orbit-spinner.tsx`):
 * - Whisper-light 14% full orbital track + 90° tapered gradient comet arc (`5% -> 55% -> 100%`).
 * - Pure RenderService GPU `rotate` animation (`850ms` linear infinite, zero JS frame callbacks).
 * - Under `reducedMotion`, replaces rotation with a calm opacity pulse (`2.4s` full cycle).
 */
@ComponentV2
export struct OrbitSpinner {
  @Param spinnerSize: number = 14;
  @Param strokeWidth: number = 0;
  @Param tone: OrbitSpinnerTone = 'secondary';
  @Param ringOpacity: number = 1;

  @Local private spinAngle: number = 0;
  @Local private pulseOpacity: number = 1;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  private baseHexRgb(): string {
    const isDark = this.store.palette.isDark;
    if (this.tone === 'muted') {
      return isDark ? '83889C' : '6E7487';
    }
    if (this.tone === 'primary') {
      return isDark ? 'F1F2F7' : '14161D';
    }
    if (this.tone === 'onAccent') {
      return isDark ? '14161D' : 'FCFCFE';
    }
    if (this.tone === 'warning') {
      return isDark ? 'F5B749' : 'B45309';
    }
    return isDark ? 'B2B6C7' : '4A5060';
  }

  private resolveCometGradient(): LinearGradient {
    const rgb = this.baseHexRgb();
    return new LinearGradient([
      { color: `#0D${rgb}`, offset: 0 },
      { color: `#8C${rgb}`, offset: 0.55 },
      { color: `#FF${rgb}`, offset: 1 }
    ]);
  }

  private resolveTrackColor(): string {
    return `#24${this.baseHexRgb()}`;
  }

  private resolvedStrokeWidth(): number {
    if (this.strokeWidth > 0) {
      return this.strokeWidth;
    }
    if (this.spinnerSize >= 24) {
      return 2.0;
    }
    return Math.max(1.4, Math.round(this.spinnerSize * 0.115 * 10) / 10);
  }

  private startMotion(): void {
    try {
      const uiCtx = this.getUIContext();
      if (this.shellStore.reducedMotion) {
        this.spinAngle = 0;
        this.pulseOpacity = 1;
        uiCtx.animateTo(
          {
            duration: 1200,
            curve: Curve.EaseInOut,
            iterations: -1,
            playMode: PlayMode.Alternate
          },
          () => {
            this.pulseOpacity = 0.42;
          }
        );
      } else {
        this.pulseOpacity = 1;
        this.spinAngle = 0;
        uiCtx.animateTo(
          {
            duration: 850,
            curve: Curve.Linear,
            iterations: -1,
            playMode: PlayMode.Normal
          },
          () => {
            this.spinAngle = 360;
          }
        );
      }
    } catch (err) {
      orbitLogWarn('OrbitSpinner', 'Failed to start spinner animation', err as Object);
    }
  }

  @Monitor('shellStore.reducedMotion')
  onReducedMotionChanged(_mon: IMonitor): void {
    this.startMotion();
  }

  aboutToDisappear(): void {
    try {
      this.getUIContext().animateTo({ duration: 0, curve: Curve.Linear }, () => {
        this.spinAngle = 0;
        this.pulseOpacity = 1;
      });
    } catch (_err) {
      this.spinAngle = 0;
      this.pulseOpacity = 1;
    }
  }

  build() {
    Progress({ value: 27, total: 100, type: ProgressType.Ring })
      .width(this.spinnerSize)
      .height(this.spinnerSize)
      .color(this.resolveCometGradient())
      .backgroundColor(this.resolveTrackColor())
      .style({
        strokeWidth: this.resolvedStrokeWidth(),
        shadow: false,
        enableSmoothEffect: false
      })
      .opacity(this.ringOpacity * this.pulseOpacity)
      .rotate({ angle: this.spinAngle })
      .onAppear(() => {
        this.startMotion();
      })
      .hitTestBehavior(HitTestMode.None)
      .flexShrink(0)
  }
}

@ComponentV2
export struct OrbitHostStatusDot {
  @Param host: HostCardDto | null = null;
  @Param dotSize: number = OrbitTokens.DOT_SIZE;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private isConnecting(): boolean {
    if (this.host === null) {
      return false;
    }
    return (
      this.host.connection_state === 'connecting_direct' ||
      this.host.connection_state === 'connecting_relay'
    );
  }

  build() {
    if (this.isConnecting()) {
      OrbitSpinner({
        spinnerSize: Math.max(11, this.dotSize + 4),
        tone: 'warning'
      })
    } else {
      Row()
        .width(this.dotSize)
        .height(this.dotSize)
        .borderRadius(this.dotSize / 2)
        .backgroundColor(resolveHostStatusColor(this.host, this.store))
        .flexShrink(0)
    }
  }
}

export interface OrbitMenuActionParams {
  icon: Resource;
  iconColor: ResourceColor;
  label: ResourceStr;
  labelColor?: ResourceColor;
  labelInfo?: ResourceStr;
  selected?: boolean;
  iconSize?: number;
}

@ComponentV2
export struct OrbitMenuActionRow {
  @Param @Require icon: Resource;
  @Param @Require iconColor: ResourceColor;
  @Param @Require label: ResourceStr;
  @Param labelColor: ResourceColor | undefined = undefined;
  @Param labelInfo: ResourceStr | undefined = undefined;
  @Param selected: boolean = false;
  @Param iconSize: number = OrbitTokens.MENU_ICON_SIZE;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    Row({ space: OrbitTokens.SPACE_MD }) {
      OrbitIcon({
        icon: this.icon,
        iconSize: this.iconSize,
        iconColor: this.iconColor
      })

      Column({ space: OrbitTokens.SPACE_MICRO }) {
        Text(this.label)
          .attributeModifier(
            orbitTextSubhead(
              this.labelColor ?? this.store.palette.fgPrimary,
              this.selected ? FontWeight.Medium : FontWeight.Normal
            )
          )
          .maxLines(this.labelInfo !== undefined ? 1 : 2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        if (this.labelInfo !== undefined) {
          Text(this.labelInfo)
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.selected) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_check'),
          iconSize: OrbitTokens.MENU_END_ICON_SIZE,
          iconColor: this.store.palette.accentPrimary
        })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_MIN_HEIGHT })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: this.labelInfo !== undefined ? OrbitTokens.SPACE_SM : OrbitTokens.SPACE_XS,
      bottom: this.labelInfo !== undefined ? OrbitTokens.SPACE_SM : OrbitTokens.SPACE_XS
    })
    .alignItems(VerticalAlign.Center)
  }
}

@ComponentV2
export struct OrbitDisclosureChevron {
  @Param expanded: boolean = false;
  @Param iconSize: number = 12;
  @Param slotSize: number = 16;
  @Param @Require iconColor: ResourceColor;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Image($r('app.media.ic_lucide_chevron_right'))
        .width(this.iconSize)
        .height(this.iconSize)
        .objectFit(ImageFit.Contain)
        .fillColor(this.iconColor)
        .rotate({ angle: this.expanded ? 90 : 0 })
        .animation(
          OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.store.shellStore.reducedMotion)
        )
        .draggable(false)
    }
    .width(this.slotSize)
    .height(this.slotSize)
    .flexShrink(0)
  }
}

@ComponentV2
export struct OrbitMenuSectionHeader {
  @Param @Require title: ResourceStr;
  @Param isFirst: boolean = true;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    Row() {
      Text(this.title)
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .height('100%')
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: this.isFirst ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM,
      bottom: 0
    })
    .alignItems(VerticalAlign.Bottom)
  }
}

@ComponentV2
export struct OrbitSheetHeader {
  @Param @Require title: ResourceStr;
  @Param subtitle: ResourceStr = '';
  @Param subtitleMono: boolean = false;
  @Param showClose: boolean = true;
  @BuilderParam trailingActions?: () => void;
  @Event onClose: () => void = () => {};

  private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private get hasSubtitle(): boolean {
    return typeof this.subtitle === 'string' ? this.subtitle.length > 0 : true;
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          Text(this.title)
            .attributeModifier(orbitTextSheetTitle(this.store.palette.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.hasSubtitle) {
            Text(this.subtitle)
              .attributeModifier(
                this.subtitleMono
                  ? orbitTextMono(this.store.palette.fgMuted)
                  : orbitTextMeta(this.store.palette.fgMuted)
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.trailingActions !== undefined) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            this.trailingActions()
          }
          .flexShrink(0)
          .alignItems(VerticalAlign.Center)
        }

        if (this.showClose) {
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
          .accessibilityText($r('app.string.common_close'))
          .onClick(() => {
            this.onClose();
          })
        }
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_MD,
        bottom: OrbitTokens.SPACE_MD
      })
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(this.store.palette.hairline)
        .width('100%')
    }
    .width('100%')
  }
}

@ComponentV2
export struct OrbitCopyIconButton {
  @Param @Require content: string;
  @Param toastLabel: ResourceStr | undefined = undefined;
  @Param accessibilityLabel: Resource = $r('app.string.action_copy');
  @Param buttonSize: number = OrbitTokens.HIT_COMPACT;
  @Param iconSize: number = 15;
  @Param iconColor: ResourceColor | undefined = undefined;

  @Local copied: boolean = false;
  private timerId: number = -1;
  private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  aboutToDisappear(): void {
    if (this.timerId !== -1) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
  }

  build() {
    Button({ type: ButtonType.Circle, stateEffect: true }) {
      OrbitIcon({
        icon: this.copied ? $r('app.media.ic_lucide_check') : $r('app.media.ic_lucide_copy'),
        iconSize: this.iconSize,
        iconColor: this.copied
          ? this.store.palette.statusDirect
          : (this.iconColor ?? this.store.palette.iconSecondary)
      })
    }
    .width(this.buttonSize)
    .height(this.buttonSize)
    .padding(0)
    .backgroundColor(Color.Transparent)
    .accessibilityText(this.accessibilityLabel)
    .onClick(() => {
      if (this.content.length === 0) {
        return;
      }
      this.store.copyToClipboard(this.content, this.toastLabel);
      this.copied = true;
      if (this.timerId !== -1) {
        clearTimeout(this.timerId);
      }
      this.timerId = setTimeout(() => {
        this.copied = false;
        this.timerId = -1;
      }, 1600);
    })
  }
}
