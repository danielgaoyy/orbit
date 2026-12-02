import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  OrbitTokens,
  orbitButtonSubhead,
  orbitInputSubhead,
  orbitTextMono,
  orbitTextSheetTitle
} from '../../theme/OrbitTokens';
import { OrbitIcon, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';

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

  @Monitor('hostId', 'pinnedProjectId', 'primaryCwd', 'initialName')
  onTargetChanged(_mon: IMonitor): void {
    const nextSig = this.targetSig();
    if (nextSig !== this.lastTargetSig) {
      this.lastTargetSig = nextSig;
      this.submitting = false;
      this.nameDraft = this.initialName.trim();
    }
  }

  private submit(): void {
    const cleanHost = this.hostId.trim();
    const cleanName = this.nameDraft.trim();
    if (this.submitting || cleanHost.length === 0 || cleanName.length === 0) {
      return;
    }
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
    Column({ space: OrbitTokens.SPACE_MD }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          Text($r('app.string.common_rename'))
            .attributeModifier(orbitTextSheetTitle(this.store.palette.fgPrimary, FontWeight.Bold))
            .maxLines(1)
          Text(this.primaryCwd)
            .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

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
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_MD
      })
      .alignItems(VerticalAlign.Center)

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
          .height(OrbitTokens.HIT_MIN)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .width('100%')
          .enabled(!this.submitting)
          .onFocus(() => {
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur(() => {
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string) => {
            this.nameDraft = val;
          })
          .onSubmit(() => {
            this.submit();
          })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })

      Row({ space: OrbitTokens.SPACE_SM }) {
        Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
          .height(42)
          .layoutWeight(1)
          .enabled(!this.submitting)
          .onClick(() => {
            this.onClose();
          })

        Button($r('app.string.common_rename'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
          .height(42)
          .layoutWeight(2)
          .enabled(!this.submitting && this.nameDraft.trim().length > 0)
          .onClick(() => {
            this.submit();
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        bottom: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.drawer)
  }
}
