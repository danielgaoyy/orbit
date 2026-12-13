import { UIUtils } from '@kit.ArkUI';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { ORBIT_COLOR } from '../../theme/OrbitTokens';
import {
  OrbitSubagentAvatarAsset,
  resolveOrbitSubagentAvatar
} from '../../model/OrbitSubagentAvatarModel';

export {
  ORBIT_SUBAGENT_AVATAR_IDS,
  ORBIT_SUBAGENT_AVATAR_ROSTER,
  OrbitAvatarSeedKeyed,
  OrbitSubagentAvatarAsset,
  assignSubagentCharacters,
  getSubagentCharacterById,
  hashSubagentAvatarSeed,
  resolveOrbitSubagentAvatar,
  resolveSubagentCharacter
} from '../../model/OrbitSubagentAvatarModel';

const BREATH_HALF_CYCLE_MS: number = 600;
const VISIBLE_AREA_RATIOS: number[] = [0.0, 0.01];

function flushAvatarUiUpdatesSafely(): void {
  try {
    UIUtils.flushUIUpdates();
  } catch (_err) {
    // Fallback when invoked outside a normal flush context (e.g., mid-layout recycle).
  }
}

function applyAvatarSyncSafely(mutate: () => void): void {
  try {
    UIUtils.applySync(mutate);
  } catch (_err) {
    mutate();
  }
}

@ComponentV2
export struct OrbitSubagentAvatar {
  @Param characterId: string = '';
  @Param seedKey: string = 'subagent';
  @Param status: string = 'completed';
  @Param avatarSize: number = 24;
  @Param showStatusBadge: boolean = true;
  @Param cutoutColor: ResourceColor = ORBIT_COLOR.canvas;

  @Local private breathOn: boolean = false;
  @Local private shellStore: OrbitShellStore = orbitRuntime().shellStore;
  private isMounted: boolean = false;
  private isVisible: boolean = true;
  private isAnimating: boolean = false;
  private reuseBreathTimerId: number = -1;

  private clearReuseBreathTimer(): void {
    if (this.reuseBreathTimerId !== -1) {
      clearTimeout(this.reuseBreathTimerId);
      this.reuseBreathTimerId = -1;
    }
  }

  private scheduleBreathSync(): void {
    this.clearReuseBreathTimer();
    if (!this.isMounted) {
      this.stopBreathAnimation(false);
      return;
    }
    this.reuseBreathTimerId = setTimeout((): void => {
      this.reuseBreathTimerId = -1;
      if (!this.isMounted) {
        return;
      }
      this.syncBreathAnimation();
    }, 0);
  }

  aboutToRecycle(): void {
    this.clearReuseBreathTimer();
    this.isMounted = false;
    this.isVisible = false;
    this.stopBreathAnimation(false);
  }

  aboutToReuse(): void {
    this.clearReuseBreathTimer();
    this.isMounted = true;
    this.isVisible = true;
    if (!this.isMounted || !this.isVisible || !this.shouldAnimate()) {
      this.stopBreathAnimation(false);
      return;
    }
    this.reuseBreathTimerId = setTimeout((): void => {
      this.reuseBreathTimerId = -1;
      if (this.isMounted && this.isVisible) {
        this.syncBreathAnimation();
      }
    }, 0);
  }

  aboutToDisappear(): void {
    this.clearReuseBreathTimer();
    this.isMounted = false;
    this.isVisible = false;
    this.stopBreathAnimation(false);
  }

  @Monitor('status', 'shellStore.reducedMotion')
  onMotionStateChanged(_mon: IMonitor): void {
    this.scheduleBreathSync();
  }

  private isActiveStatus(): boolean {
    return this.status === 'running' || this.status === 'awaiting_permission';
  }

  private shouldAnimate(): boolean {
    return this.isActiveStatus() && !this.shellStore.reducedMotion;
  }

  private syncBreathAnimation(): void {
    if (!this.isMounted || !this.isVisible || !this.shouldAnimate()) {
      this.stopBreathAnimation();
      return;
    }
    if (this.isAnimating) {
      return;
    }
    const duration = OrbitTheme.resolveDuration(BREATH_HALF_CYCLE_MS, this.shellStore.reducedMotion);
    if (duration <= 0) {
      this.stopBreathAnimation();
      return;
    }
    this.breathOn = false;
    this.isAnimating = true;
    try {
      const uiCtx: UIContext = this.getUIContext();
      flushAvatarUiUpdatesSafely();
      uiCtx.animateTo(
        {
          duration: duration,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate
        },
        (): void => {
          applyAvatarSyncSafely((): void => {
            this.breathOn = true;
          });
        }
      );
    } catch (_err) {
      this.isAnimating = false;
      this.breathOn = false;
    }
  }

  private stopBreathAnimation(allowFlush: boolean = true): void {
    if (!this.isAnimating && !this.breathOn) {
      return;
    }
    this.isAnimating = false;
    if (!allowFlush) {
      this.breathOn = false;
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      flushAvatarUiUpdatesSafely();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applyAvatarSyncSafely((): void => {
          this.breathOn = false;
        });
      });
    } catch (_err) {
      this.breathOn = false;
    }
  }

  @Computed
  get clampedSize(): number {
    if (this.avatarSize <= 18) {
      return 18;
    }
    if (this.avatarSize <= 20) {
      return 20;
    }
    if (this.avatarSize <= 24) {
      return 24;
    }
    return 28;
  }

  @Computed
  get showTerminalBadge(): boolean {
    return (
      this.showStatusBadge &&
      (this.status === 'completed' || this.status === 'failed' || this.status === 'canceled')
    );
  }

  @Computed
  get terminalBadgeColor(): ResourceColor {
    if (this.status === 'completed') {
      return ORBIT_COLOR.statusDirect;
    }
    if (this.status === 'failed') {
      return ORBIT_COLOR.statusDanger;
    }
    return ORBIT_COLOR.fgMuted;
  }

  @Computed
  get resolvedAsset(): OrbitSubagentAvatarAsset {
    return resolveOrbitSubagentAvatar(this.characterId, this.seedKey);
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      Stack({ alignContent: Alignment.Center }) {
        Image(this.resolvedAsset.media)
          .width(this.clampedSize)
          .height(this.clampedSize)
          .objectFit(ImageFit.Contain)
          .draggable(false)
      }
      .width(this.clampedSize)
      .height(this.clampedSize)
      .borderRadius(this.clampedSize / 2)
      .backgroundColor(this.resolvedAsset.bgColor)
      .border(
        this.status === 'awaiting_permission'
          ? { width: 1.5, color: ORBIT_COLOR.statusWarning }
          : { width: 0.5, color: ORBIT_COLOR.hairline }
      )
      .clip(true)
      .opacity(this.breathOn ? 0.78 : 1.0)
      .scale(
        this.breathOn
          ? { x: 1.04, y: 1.04 }
          : { x: 1.0, y: 1.0 }
      )

      if (this.showTerminalBadge) {
        Row() {
          SymbolGlyph(
            this.status === 'completed'
              ? $r('sys.symbol.checkmark')
              : $r('sys.symbol.xmark')
          )
            .fontSize(6)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Bold)
            .fontColor([ORBIT_COLOR.onAccent])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(9)
        .height(9)
        .borderRadius(4.5)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .backgroundColor(this.terminalBadgeColor)
        .border({ width: 1.5, color: this.cutoutColor })
        .offset({ x: 1, y: 1 })
        .accessibilityLevel('no')
      }
    }
    .width(this.clampedSize)
    .height(this.clampedSize)
    .flexShrink(0)
    .accessibilityText(this.resolvedAsset.nameResource)
    .onAppear((): void => {
      this.isMounted = true;
      this.scheduleBreathSync();
    })
    .onDisAppear((): void => {
      this.clearReuseBreathTimer();
      this.isMounted = false;
      this.isVisible = false;
      this.stopBreathAnimation(false);
    })
    .onVisibleAreaChange(VISIBLE_AREA_RATIOS, (isExpanding: boolean, currentRatio: number): void => {
      this.isVisible = currentRatio > 0 || isExpanding;
      this.scheduleBreathSync();
    })
  }
}
