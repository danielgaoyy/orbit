import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import {
  CreateWorkspaceV2RequestDto,
  basenameOfPath
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitSheetHeader,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';

/**
 * Create Workspace v2 Sheet (PR-5).
 * Supports both Local and Git Worktree workspaces (branch_off / checkout_branch / checkout_pr).
 */
@ComponentV2
export struct CreateWorkspaceV2Sheet {
  @Param hostId: string = '';
  @Param sourceCwd: string = '';
  @Param projectTitle: string = '';
  @Event onClose: () => void = () => {};

  @Local private titleInput: string = '';
  @Local private isolation: string = 'worktree';
  @Local private worktreeMode: string = 'branch_off';
  @Local private branchInput: string = '';
  @Local private baseRefInput: string = '';
  @Local private prNumberInput: string = '';
  @Local private isolationItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.workspace_isolation_worktree') },
    { text: $r('app.string.workspace_isolation_local') }
  ]);
  @Local private worktreeModeItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.workspace_mode_branch_off') },
    { text: $r('app.string.workspace_mode_checkout_branch') },
    { text: $r('app.string.workspace_mode_checkout_pr') }
  ]);

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToDisappear(): void {
    this.store.shellStore.setTextInputFocused(false);
  }

  @Computed
  get isolationIndex(): number {
    return this.isolation === 'local' ? 1 : 0;
  }

  @Computed
  get worktreeModeIndex(): number {
    if (this.worktreeMode === 'checkout_branch') {
      return 1;
    }
    if (this.worktreeMode === 'checkout_pr') {
      return 2;
    }
    return 0;
  }

  private closeSheet(): void {
    this.store.shellStore.setTextInputFocused(false);
    dismissHarmonyKeyboard(this.getUIContext());
    this.onClose();
  }

  private submitCreate(): void {
    const cleanHost = this.hostId.trim();
    const cleanCwd = this.sourceCwd;
    if (cleanHost.length === 0 || cleanCwd.trim().length === 0) {
      return;
    }
    this.store.shellStore.setTextInputFocused(false);
    dismissHarmonyKeyboard(this.getUIContext());
    const parsedPr = this.prNumberInput.trim().length > 0 ? Number.parseInt(this.prNumberInput.trim(), 10) : NaN;
    const req: CreateWorkspaceV2RequestDto = {
      host_id: cleanHost,
      source_cwd: cleanCwd,
      title: this.titleInput.trim().length > 0 ? this.titleInput.trim() : null,
      isolation: this.isolation,
      worktree_mode: this.isolation === 'worktree' ? this.worktreeMode : 'branch_off',
      worktree_branch: this.isolation === 'worktree' && this.branchInput.trim().length > 0
        ? this.branchInput.trim()
        : null,
      base_ref: this.isolation === 'worktree' && this.baseRefInput.trim().length > 0
        ? this.baseRefInput.trim()
        : null,
      pr_number: this.isolation === 'worktree' && this.worktreeMode === 'checkout_pr' && Number.isFinite(parsedPr) && parsedPr > 0
        ? parsedPr
        : null
    };
    const ok = this.store.createWorkspaceV2(req);
    if (ok) {
      this.onClose();
    }
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.workspace_new_v2'),
        subtitle: this.projectTitle.length > 0 ? this.projectTitle : basenameOfPath(this.sourceCwd),
        subtitleMono: true,
        onClose: (): void => {
          this.closeSheet();
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          TextInput({
            placeholder: $r('app.string.workspace_title_placeholder'),
            text: this.titleInput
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
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string): void => {
              this.titleInput = val;
            })

          CapsuleSegmentButtonV2({
            items: this.isolationItems,
            selectedIndex: this.isolationIndex,
            onItemClicked: (idx: number): void => {
              const nextIsolation = idx === 1 ? 'local' : 'worktree';
              if (this.isolation !== nextIsolation) {
                this.isolation = nextIsolation;
                this.store.triggerHapticPreset('selection');
              }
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
              start: LengthMetrics.vp(6),
              end: LengthMetrics.vp(6)
            }
          })
            .width('100%')

          if (this.isolation === 'worktree') {
            Column({ space: OrbitTokens.SPACE_SM }) {
              CapsuleSegmentButtonV2({
                items: this.worktreeModeItems,
                selectedIndex: this.worktreeModeIndex,
                onItemClicked: (idx: number): void => {
                  const nextMode = idx === 1
                    ? 'checkout_branch'
                    : (idx === 2 ? 'checkout_pr' : 'branch_off');
                  if (this.worktreeMode !== nextMode) {
                    this.worktreeMode = nextMode;
                    this.store.triggerHapticPreset('selection');
                  }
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

              if (this.worktreeMode === 'checkout_pr') {
                TextInput({
                  placeholder: $r('app.string.workspace_pr_number_placeholder'),
                  text: this.prNumberInput
                })
                  .attributeModifier(
                    orbitInputMono(
                      this.store.palette.fgPrimary,
                      this.store.palette.fgMuted,
                      this.store.palette.recessed
                    )
                  )
                  .type(InputType.Number)
                  .constraintSize({ minHeight: 44 })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .width('100%')
                  .onFocus((): void => {
                    this.store.shellStore.setTextInputFocused(true);
                  })
                  .onBlur((): void => {
                    this.store.shellStore.setTextInputFocused(false);
                  })
                  .onChange((val: string): void => {
                    this.prNumberInput = val;
                  })
              } else {
                TextInput({
                  placeholder: $r('app.string.workspace_branch_placeholder'),
                  text: this.branchInput
                })
                  .attributeModifier(
                    orbitInputMono(
                      this.store.palette.fgPrimary,
                      this.store.palette.fgMuted,
                      this.store.palette.recessed
                    )
                  )
                  .constraintSize({ minHeight: 44 })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .width('100%')
                  .onFocus((): void => {
                    this.store.shellStore.setTextInputFocused(true);
                  })
                  .onBlur((): void => {
                    this.store.shellStore.setTextInputFocused(false);
                  })
                  .onChange((val: string): void => {
                    this.branchInput = val;
                  })

                TextInput({
                  placeholder: $r('app.string.workspace_base_ref_placeholder'),
                  text: this.baseRefInput
                })
                  .attributeModifier(
                    orbitInputMono(
                      this.store.palette.fgPrimary,
                      this.store.palette.fgMuted,
                      this.store.palette.recessed
                    )
                  )
                  .constraintSize({ minHeight: 44 })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .width('100%')
                  .onFocus((): void => {
                    this.store.shellStore.setTextInputFocused(true);
                  })
                  .onBlur((): void => {
                    this.store.shellStore.setTextInputFocused(false);
                  })
                  .onChange((val: string): void => {
                    this.baseRefInput = val;
                  })
              }
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
          }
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
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .onClick((): void => {
            this.closeSheet();
          })

        Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .layoutWeight(2)
          .onClick((): void => {
            this.submitCreate();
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
