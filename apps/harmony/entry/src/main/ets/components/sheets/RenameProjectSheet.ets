import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonSubhead,
  orbitInputSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitSheetHeader,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';

/**
 * Single-modal Project Rename Sheet (`route.kind === 'rename_project'`).
 * Aligns HarmonyOS project renaming with Desktop's `renameProject` (`upsertProject` by pinned ID or cwd).
 */
@ComponentV2
export struct RenameProjectSheet {
  @Param hostId: string = '';
  @Param pinnedProjectId: string = '';
  @Param primaryCwd: string = '';
  @Param directories: string[] = [];
  @Param initialName: string = '';
  @Event onClose: () => void = () => {};

  @Local private nameDraft: string = '';
  @Local private submitting: boolean = false;

  private lastTargetSig: string = '';
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  private targetSig(): string {
    return `${this.hostId.trim()}::${this.pinnedProjectId.trim()}::${this.primaryCwd}`;
  }

  aboutToAppear(): void {
    this.lastTargetSig = this.targetSig();
    this.nameDraft = this.initialName.trim();
  }

  aboutToDisappear(): void {
    this.store.shellStore.setTextInputFocused(false);
  }

  @Monitor('hostId', 'pinnedProjectId', 'primaryCwd', 'initialName')
  onTargetChanged(_mon: IMonitor): void {
    const nextSig = this.targetSig();
    if (nextSig !== this.lastTargetSig) {
      this.lastTargetSig = nextSig;
      this.submitting = false;
      this.nameDraft = this.initialName.trim();
    }
  }

  private closeSheet(): void {
    this.store.shellStore.setTextInputFocused(false);
    dismissHarmonyKeyboard(this.getUIContext());
    this.onClose();
  }

  private submit(): void {
    const cleanHost = this.hostId.trim();
    const cleanName = this.nameDraft.trim();
    if (this.submitting || cleanHost.length === 0 || cleanName.length === 0) {
      return;
    }
    this.store.shellStore.setTextInputFocused(false);
    dismissHarmonyKeyboard(this.getUIContext());
    if (cleanName === this.initialName.trim()) {
      this.onClose();
      return;
    }
    this.submitting = true;
    const dirs = this.directories.length > 0 ? this.directories : [this.primaryCwd];
    const ok = this.store.renameProject(cleanHost, this.pinnedProjectId, dirs, cleanName);
    this.submitting = false;
    if (ok) {
      this.onClose();
    }
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.common_rename'),
        subtitle: this.primaryCwd,
        subtitleMono: true,
        onClose: (): void => {
          this.closeSheet();
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_SM }) {
          TextInput({
            placeholder: $r('app.string.common_rename'),
            text: this.nameDraft
          })
            .attributeModifier(
              orbitInputSubhead(
                this.store.palette.fgPrimary,
                this.store.palette.fgMuted,
                this.store.palette.recessed
              )
            )
            .constraintSize({ minHeight: 44 })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .width('100%')
            .enabled(!this.submitting)
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string): void => {
              this.nameDraft = val;
            })
            .onSubmit((): void => {
              this.submit();
            })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_MD,
          bottom: OrbitTokens.SPACE_MD
        })
      }
      .width('100%')
      .layoutWeight(1)
      .edgeEffect(EdgeEffect.None)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      .onWillScroll(
        (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (isUserInitiatedScrollSource(scrollSource) && Math.abs(yOffset) > 1) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )

      Row({ space: OrbitTokens.SPACE_SM }) {
        Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
          .constraintSize({ minHeight: 44 })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .enabled(!this.submitting)
          .onClick((): void => {
            this.closeSheet();
          })

        Button($r('app.string.common_rename'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
          .constraintSize({ minHeight: 44 })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .layoutWeight(2)
          .enabled(!this.submitting && this.nameDraft.trim().length > 0)
          .onClick((): void => {
            this.submit();
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_SM
          : Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.drawer)
  }
}
