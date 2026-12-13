import { OrbitScopedActionOutcome } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonSubhead,
  orbitInputSubhead,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';

/**
 * Single-modal Workspace Rename Sheet (`route.kind === 'rename_workspace'`).
 * Captures immutable `(hostId, workspaceId)` and waits for authoritative daemon `Ack`
 * via `store.renameWorkspace(...)` before showing feedback or closing (R2-P1-2 / R2-P1-4).
 */
@ComponentV2
export struct RenameWorkspaceSheet {
  @Param hostId: string = '';
  @Param workspaceId: string = '';
  @Param agentId: string = '';
  @Param initialTitle: string = '';
  @Event onClose: () => void = () => {};

  @Local private titleDraft: string = '';
  @Local private submitting: boolean = false;

  private lastTargetSig: string = '';
  private submitSeq: number = 0;
  private disposed: boolean = false;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  private isSessionMode(): boolean {
    return this.agentId.trim().length > 0;
  }

  private targetSig(): string {
    return `${this.hostId.trim()}::${this.workspaceId.trim()}::${this.agentId.trim()}`;
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastTargetSig = this.targetSig();
    this.titleDraft = this.initialTitle.trim();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.submitSeq += 1;
    this.store.shellStore.setTextInputFocused(false);
  }

  @Monitor('hostId', 'workspaceId', 'agentId', 'initialTitle')
  onTargetChanged(_mon: IMonitor): void {
    const nextSig = this.targetSig();
    if (nextSig !== this.lastTargetSig) {
      this.lastTargetSig = nextSig;
      this.submitSeq += 1;
      this.submitting = false;
      this.titleDraft = this.initialTitle.trim();
    }
  }

  private closeSheet(): void {
    this.store.shellStore.setTextInputFocused(false);
    dismissHarmonyKeyboard(this.getUIContext());
    this.onClose();
  }

  private async submit(): Promise<void> {
    const cleanHost = this.hostId.trim();
    const cleanWs = this.workspaceId.trim();
    const cleanAgent = this.agentId.trim();
    const cleanTitle = this.titleDraft.trim();
    if (this.submitting || cleanHost.length === 0 || cleanTitle.length === 0) {
      return;
    }
    if (cleanAgent.length > 0) {
      dismissHarmonyKeyboard(this.getUIContext());
      const ok = this.store.renameSession(cleanHost, cleanAgent, cleanTitle);
      if (ok) {
        this.store.showToastResource($r('app.string.header_session_renamed'), false);
        this.store.triggerHapticPreset('success');
        this.onClose();
      }
      return;
    }
    if (cleanWs.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    const sig = this.targetSig();
    const originActiveHostId = this.store.selectedHostId;
    const originHostEpoch = this.store.hostSelectionEpoch;
    this.submitSeq += 1;
    const seq = this.submitSeq;
    this.submitting = true;
    let outcome: OrbitScopedActionOutcome<boolean> = await this.store
      .renameWorkspace(cleanHost, cleanWs, cleanTitle)
      .catch((err: Object): OrbitScopedActionOutcome<boolean> => {
        const detail = err instanceof Error ? err.message.trim() : String(err).trim();
        const failed: OrbitScopedActionOutcome<boolean> = {
          ok: false,
          data: null,
          errorDetail: detail
        };
        return failed;
      });
    if (this.disposed || seq !== this.submitSeq) {
      this.submitting = false;
      return;
    }
    this.submitting = false;
    // R3-P1-4: Never surface toast, haptic, error, or close sheet if the user switched host
    // (`h1 -> h2` or `h1 -> h2 -> h1`) or rebound the sheet while the rename RPC was in flight.
    if (
      sig !== this.targetSig() ||
      this.store.selectedHostId !== originActiveHostId ||
      this.store.hostSelectionEpoch !== originHostEpoch
    ) {
      return;
    }
    if (outcome.ok) {
      this.store.showToastResource($r('app.string.workspace_renamed_toast'), false);
      this.store.triggerHapticPreset('success');
      this.onClose();
    } else {
      this.store.showToastResource(
        outcome.errorDetail.length > 0
          ? $r('app.string.workspace_rename_failed_detail', outcome.errorDetail)
          : $r('app.string.workspace_rename_failed'),
        true,
        outcome.errorDetail
      );
    }
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: this.isSessionMode()
          ? $r('app.string.header_rename_session_title')
          : $r('app.string.workspace_rename_title'),
        subtitle: this.isSessionMode() ? this.agentId : this.workspaceId,
        subtitleMono: true,
        onClose: (): void => {
          this.closeSheet();
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_SM }) {
          TextInput({
            placeholder: this.isSessionMode()
              ? $r('app.string.header_rename_session_placeholder')
              : $r('app.string.workspace_rename_placeholder'),
            text: this.titleDraft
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
              this.titleDraft = val;
            })
            .onSubmit((): void => {
              void this.submit();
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

        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            if (this.submitting) {
              OrbitSpinner({
                spinnerSize: 14,
                tone: 'onAccent'
              })
            }
            Text($r('app.string.workspace_rename_confirm'))
              .attributeModifier(orbitTextSubhead(this.store.palette.onAccent, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
          .backgroundColor(this.store.palette.accentPrimaryFill)
          .constraintSize({ minHeight: 44 })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .layoutWeight(2)
          .enabled(!this.submitting && this.titleDraft.trim().length > 0)
          .onClick((): void => {
            void this.submit();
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
