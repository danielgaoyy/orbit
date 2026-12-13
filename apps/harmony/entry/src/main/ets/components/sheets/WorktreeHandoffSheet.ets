import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import {
  ExecuteWorktreeHandoffRequestDto,
  HandoffFileChangeDto,
  OrbitHandoffGuardState,
  PreviewWorktreeHandoffRequestDto,
  WorktreeHandoffOutcomeDto,
  WorktreeHandoffPreviewDto,
  basenameOfPath,
  evaluateWorktreeHandoffGuards
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitSurfaceModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInteractiveRowBg,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
  orbitSwitchPointColor,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitHeaderIconButton,
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';

interface WorktreeHandoffFileRowVm {
  key: string;
  file: HandoffFileChangeDto;
}

/**
 * Bidirectional Git Worktree <-> Local Handoff Sheet (PR-5).
 * Strictly bound to `(hostId, workspaceId, sourceAgentId)` with monotonic request sequencing
 * so cross-session switches never leak preview data or execute against the wrong workspace.
 */
@ComponentV2
export struct WorktreeHandoffSheet {
  @Param hostId: string = '';
  @Param workspaceId: string = '';
  @Param sourceAgentId: string = '';
  @Param cwd: string = '';
  @Param title: string = '';
  @Event onClose: () => void = () => {};

  @Local private handoffDirection: string = 'worktree_to_local';
  @Local private handoffMode: string = 'apply';
  @Local private includeCommitted: boolean = true;
  @Local private allowThreeWay: boolean = false;
  @Local private branchInput: string = '';
  @Local private preview: WorktreeHandoffPreviewDto | null = null;
  @Local private hasPreviewError: boolean = false;
  @Local private previewError: string = '';
  @Local private outcome: WorktreeHandoffOutcomeDto | null = null;
  @Local private loadingPreview: boolean = false;
  @Local private executing: boolean = false;
  @Local private directionItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.handoff_dir_to_local') },
    { text: $r('app.string.handoff_dir_to_worktree') }
  ]);
  @Local private modeItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.handoff_mode_apply') },
    { text: $r('app.string.handoff_mode_move') }
  ]);

  private lastTargetSig: string = '';
  private previewReqSeq: number = 0;
  private executeReqSeq: number = 0;
  private disposed: boolean = false;
  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private autoRevalidate: OrbitAutoRevalidateController | null = null;

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `worktree_handoff:${this.targetSig()}`,
        focusCooldownMs: 12_000,
        pollIntervalMs: 30_000,
        maxPollTicks: 8,
        shouldSkip: (): boolean =>
          this.disposed || this.executing || this.loadingPreview || this.outcome !== null,
        onRevalidate: async (): Promise<void> => {
          await this.refreshPreview(true);
        }
      });
    }
    return this.autoRevalidate;
  }

  private targetSig(): string {
    return `${this.hostId}|${this.workspaceId}|${this.sourceAgentId}`;
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastTargetSig = this.targetSig();
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
    this.previewReqSeq += 1;
    this.executeReqSeq += 1;
    this.store.shellStore.setTextInputFocused(false);
  }

  @Monitor('hostId', 'workspaceId', 'sourceAgentId')
  onTargetChanged(_mon: IMonitor): void {
    const nextSig = this.targetSig();
    if (nextSig !== this.lastTargetSig) {
      this.lastTargetSig = nextSig;
      this.previewReqSeq += 1;
      this.executeReqSeq += 1;
      this.preview = null;
      this.hasPreviewError = false;
      this.previewError = '';
      this.outcome = null;
      this.loadingPreview = false;
      this.executing = false;
      this.allowThreeWay = false;
      this.branchInput = '';
      void this.refreshPreview();
    }
  }

  private closeSheet(): void {
    this.store.shellStore.setTextInputFocused(false);
    dismissHarmonyKeyboard(this.getUIContext());
    this.onClose();
  }

  private async refreshPreview(silent: boolean = false): Promise<void> {
    if (this.executing) {
      return;
    }
    const cleanHost = this.hostId.trim();
    const cleanWs = this.workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      this.preview = null;
      this.hasPreviewError = false;
      this.previewError = '';
      return;
    }
    const sig = this.targetSig();
    this.previewReqSeq += 1;
    const seq = this.previewReqSeq;
    this.loadingPreview = true;
    this.hasPreviewError = false;
    this.previewError = '';
    if (!silent) {
      this.outcome = null;
    }
    const req: PreviewWorktreeHandoffRequestDto = {
      host_id: cleanHost,
      workspace_id: cleanWs,
      source_agent_id: this.sourceAgentId.trim().length > 0 ? this.sourceAgentId.trim() : null,
      direction: this.handoffDirection,
      target_workspace_id: null,
      include_committed: this.includeCommitted
    };
    try {
      const res = await this.store.previewScopedWorktreeHandoff(req);
      if (!this.disposed && !this.executing && seq === this.previewReqSeq && sig === this.targetSig()) {
        this.preview = res.ok ? res.data : null;
        this.hasPreviewError = !res.ok;
        this.previewError = res.ok ? '' : res.errorDetail;
        if (!res.ok && !silent) {
          this.store.showToastResource(
            res.errorDetail.length > 0
              ? $r('app.string.handoff_preview_failed_detail', res.errorDetail)
              : $r('app.string.handoff_preview_failed'),
            true,
            res.errorDetail
          );
        }
      }
    } finally {
      if (!this.disposed && seq === this.previewReqSeq && sig === this.targetSig()) {
        this.loadingPreview = false;
      }
    }
  }

  private confirmOrRunExecute(): void {
    if (!this.canExecute) {
      return;
    }
    const isMove = this.handoffMode === 'move';
    const isThreeWay = this.guardState.canOfferThreeWay && this.allowThreeWay;
    if (!isMove && !isThreeWay) {
      void this.runExecute();
      return;
    }
    this.getUIContext().showAlertDialog({
      title: isMove
        ? $r('app.string.handoff_confirm_move_title')
        : $r('app.string.handoff_confirm_three_way_title'),
      message: isMove
        ? $r('app.string.handoff_confirm_move_message')
        : $r('app.string.handoff_confirm_three_way_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: $r('app.string.handoff_execute'),
        fontColor: isMove ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.accentPrimary,
        action: (): void => {
          void this.runExecute();
        }
      }
    });
  }

  private async runExecute(): Promise<void> {
    if (!this.canExecute) {
      return;
    }
    const cleanHost = this.hostId.trim();
    const cleanWs = this.workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    const sig = this.targetSig();
    // Freeze target & parameters and invalidate any earlier in-flight preview without colliding with executeReqSeq.
    this.previewReqSeq += 1;
    this.loadingPreview = false;
    this.executeReqSeq += 1;
    const execSeq = this.executeReqSeq;
    this.executing = true;
    const frozenDirection = this.handoffDirection;
    const frozenMode = this.handoffMode;
    const frozenIncludeCommitted = this.includeCommitted;
    const frozenBranch = this.branchInput.trim().length > 0 ? this.branchInput.trim() : null;
    const frozenAllowThreeWay = this.guardState.canOfferThreeWay && this.allowThreeWay;
    const req: ExecuteWorktreeHandoffRequestDto = {
      host_id: cleanHost,
      workspace_id: cleanWs,
      source_agent_id: this.sourceAgentId.trim().length > 0 ? this.sourceAgentId.trim() : null,
      direction: frozenDirection,
      mode: frozenMode,
      target_workspace_id: null,
      include_committed: frozenIncludeCommitted,
      branch: frozenBranch,
      allow_three_way_conflicts: frozenAllowThreeWay
    };
    try {
      const res = await this.store.executeScopedWorktreeHandoff(req);
      if (!this.disposed && execSeq === this.executeReqSeq && sig === this.targetSig()) {
        if (res.ok && res.data !== null) {
          this.outcome = res.data;
          this.store.showToastResource(this.localizedOutcomeResource(res.data), false);
          this.store.triggerHapticPreset('success');
        } else {
          this.store.showToastResource(
            res.errorDetail.length > 0
              ? $r('app.string.handoff_execute_failed_detail', res.errorDetail)
              : $r('app.string.handoff_execute_failed'),
            true,
            res.errorDetail
          );
        }
      }
    } finally {
      if (!this.disposed && execSeq === this.executeReqSeq && sig === this.targetSig()) {
        this.executing = false;
      }
    }
  }

  @Computed
  get guardState(): OrbitHandoffGuardState {
    return evaluateWorktreeHandoffGuards(
      this.preview,
      this.handoffDirection,
      null,
      this.allowThreeWay,
      this.loadingPreview,
      this.executing
    );
  }

  @Computed
  get canExecute(): boolean {
    return this.guardState.canExecute;
  }

  @Computed
  get directionIndex(): number {
    return this.handoffDirection === 'local_to_worktree' ? 1 : 0;
  }

  @Computed
  get modeIndex(): number {
    return this.handoffMode === 'move' ? 1 : 0;
  }

  @Computed
  get cardSurfaceMod(): OrbitSurfaceModifier {
    return OrbitTheme.raisedCard(this.store.palette);
  }

  @Computed
  get previewFileRows(): WorktreeHandoffFileRowVm[] {
    if (this.preview === null || this.preview.files.length === 0) {
      return [];
    }
    const files = this.preview.files;
    const seen: Map<string, number> = new Map<string, number>();
    const out: WorktreeHandoffFileRowVm[] = [];
    for (let i = 0; i < files.length; i++) {
      const f = files[i];
      const base = `hf_${f.path}`;
      const count = seen.get(base) ?? 0;
      seen.set(base, count + 1);
      out.push({
        key: count === 0 ? base : `${base}#${count}`,
        file: f
      });
    }
    return out;
  }

  private localizedOutcomeResource(outcome: WorktreeHandoffOutcomeDto): Resource {
    const fileCount = Math.max(0, Math.floor(outcome.applied_files));
    const isMove = outcome.mode === 'move';
    const wsBranch = outcome.target_workspace !== undefined && outcome.target_workspace !== null
      ? (outcome.target_workspace.git_branch ?? '').trim()
      : '';
    const wsTitle = outcome.target_workspace !== undefined && outcome.target_workspace !== null
      ? outcome.target_workspace.title.trim()
      : '';
    const targetLabel = wsBranch.length > 0
      ? wsBranch
      : (wsTitle.length > 0 ? wsTitle : basenameOfPath(outcome.target_cwd).trim());
    if (targetLabel.length > 0) {
      return isMove
        ? $r('app.string.handoff_success_move_branch', fileCount, targetLabel)
        : $r('app.string.handoff_success_apply_branch', fileCount, targetLabel);
    }
    return isMove
      ? $r('app.string.handoff_success_move', fileCount)
      : $r('app.string.handoff_success_apply', fileCount);
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.handoff_title'),
        subtitle: this.title.length > 0 ? this.title : basenameOfPath(this.cwd),
        subtitleMono: true,
        onClose: (): void => {
          this.closeSheet();
        }
      })

      List({ space: OrbitTokens.SPACE_MD }) {
        // Direction Selector
        ListItem() {
          CapsuleSegmentButtonV2({
            items: this.directionItems,
            selectedIndex: this.directionIndex,
            onItemClicked: (idx: number): void => {
              const nextDir = idx === 1 ? 'local_to_worktree' : 'worktree_to_local';
              if (!this.executing && this.handoffDirection !== nextDir) {
                this.handoffDirection = nextDir;
                this.store.triggerHapticPreset('selection');
                void this.refreshPreview();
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
            .enabled(!this.executing)
            .opacity(this.executing ? 0.55 : 1)
        }

        // Mode Selector (Apply vs Move)
        ListItem() {
          CapsuleSegmentButtonV2({
            items: this.modeItems,
            selectedIndex: this.modeIndex,
            onItemClicked: (idx: number): void => {
              const nextMode = idx === 1 ? 'move' : 'apply';
              if (!this.executing && this.handoffMode !== nextMode) {
                this.handoffMode = nextMode;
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
            .enabled(!this.executing)
            .opacity(this.executing ? 0.55 : 1)
        }

        // Options Card
        ListItem() {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              Text($r('app.string.handoff_include_committed'))
                .attributeModifier(orbitTextBody(this.store.palette.fgPrimary))
                .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.includeCommitted })
                .selectedColor(this.store.palette.accentPrimaryFill)
                .switchPointColor(orbitSwitchPointColor(this.includeCommitted))
                .accessibilityText($r('app.string.handoff_include_committed'))
                .enabled(!this.executing)
                .onChange((isOn: boolean): void => {
                  if (!this.executing && isOn !== this.includeCommitted) {
                    this.includeCommitted = isOn;
                    this.store.triggerHapticPreset('selection');
                    void this.refreshPreview();
                  }
                })
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_XS,
              right: OrbitTokens.SPACE_XS,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .borderRadius(OrbitTokens.RADIUS_SM)
            .attributeModifier(
              orbitInteractiveRowBg(Color.Transparent, this.store.palette.subtleSurface, !this.executing)
            )
            .alignItems(VerticalAlign.Center)
            .onClick((): void => {
              if (!this.executing) {
                this.includeCommitted = !this.includeCommitted;
                this.store.triggerHapticPreset('selection');
                void this.refreshPreview();
              }
            })

            if (this.handoffDirection === 'local_to_worktree') {
              TextInput({
                placeholder: $r('app.string.handoff_branch_placeholder'),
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
                .enabled(!this.executing)
                .onFocus((): void => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur((): void => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((val: string): void => {
                  if (!this.executing) {
                    this.branchInput = val;
                  }
                })
            }
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_MD)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(this.cardSurfaceMod)
        }

        // Dry-Run Preview Status / Loading / Error Retry
        if (this.loadingPreview) {
          ListItem() {
            Row({ space: OrbitTokens.SPACE_SM }) {
              OrbitSpinner({
                spinnerSize: 15,
                tone: 'secondary'
              })
              Text($r('app.string.handoff_preview_refresh'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .padding(OrbitTokens.SPACE_LG)
          }
        } else if (this.hasPreviewError && this.preview === null) {
          ListItem() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Text(
                this.previewError.length > 0
                  ? $r('app.string.handoff_preview_failed_detail', this.previewError)
                  : $r('app.string.handoff_preview_failed')
              )
                .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                .width('100%')

              Button($r('app.string.common_retry'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .enabled(!this.executing && !this.loadingPreview)
                .onClick((): void => {
                  this.store.triggerHapticPreset('selection');
                  void this.refreshPreview();
                })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .backgroundColor(this.store.palette.statusDangerSoft)
          }
        } else if (this.preview !== null) {
          ListItem() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              if (this.guardState.hasHardBlocker) {
                Column({ space: OrbitTokens.SPACE_XS }) {
                  Text($r('app.string.handoff_hard_blocker'))
                    .attributeModifier(orbitTextSubhead(this.store.palette.statusDanger, FontWeight.Bold))
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_SM)
                .backgroundColor(this.store.palette.statusDangerSoft)
                .borderRadius(OrbitTokens.RADIUS_MD)
              } else if (this.guardState.hasUntrackedConflict) {
                Column({ space: OrbitTokens.SPACE_XS }) {
                  Text($r('app.string.handoff_conflicts_warning', this.preview.conflicts.length))
                    .attributeModifier(orbitTextSubhead(this.store.palette.statusDanger, FontWeight.Bold))
                    .fontFeature('"tnum" 1')
                  Text($r('app.string.handoff_untracked_conflict'))
                    .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_SM)
                .backgroundColor(this.store.palette.statusDangerSoft)
                .borderRadius(OrbitTokens.RADIUS_MD)
              } else if (this.guardState.hasConflicts) {
                Column({ space: OrbitTokens.SPACE_XS }) {
                  Text($r('app.string.handoff_conflicts_warning', this.preview.conflicts.length))
                    .attributeModifier(orbitTextSubhead(this.store.palette.statusDanger, FontWeight.Bold))
                    .fontFeature('"tnum" 1')
                  if (this.guardState.canOfferThreeWay) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text($r('app.string.handoff_allow_three_way'))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary))
                        .layoutWeight(1)
                      Toggle({ type: ToggleType.Switch, isOn: this.allowThreeWay })
                        .selectedColor(this.store.palette.statusDanger)
                        .switchPointColor(orbitSwitchPointColor(this.allowThreeWay))
                        .accessibilityText($r('app.string.handoff_allow_three_way'))
                        .enabled(!this.executing)
                        .onChange((isOn: boolean): void => {
                          if (!this.executing && isOn !== this.allowThreeWay) {
                            this.allowThreeWay = isOn;
                            this.store.triggerHapticPreset('selection');
                          }
                        })
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                    .alignItems(VerticalAlign.Center)
                    .onClick((): void => {
                      if (!this.executing) {
                        this.allowThreeWay = !this.allowThreeWay;
                        this.store.triggerHapticPreset('selection');
                      }
                    })
                  }
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_SM)
                .backgroundColor(this.store.palette.statusDangerSoft)
                .borderRadius(OrbitTokens.RADIUS_MD)
              } else if (
                this.preview.can_apply_cleanly &&
                (this.preview.files.length > 0 || this.handoffDirection === 'local_to_worktree')
              ) {
                Text($r('app.string.handoff_clean_preview', this.preview.files.length))
                  .attributeModifier(orbitTextMeta(this.store.palette.statusDirect, FontWeight.Medium))
                  .fontFeature('"tnum" 1')
                  .width('100%')
              } else {
                Text($r('app.string.handoff_empty_preview'))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                  .width('100%')
              }

              if (this.preview.warning !== undefined && this.preview.warning !== null && this.preview.warning.length > 0) {
                Text(this.preview.warning)
                  .attributeModifier(orbitTextMeta(this.store.palette.statusWarning))
                  .width('100%')
              }
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .attributeModifier(this.cardSurfaceMod)
          }

          if (this.previewFileRows.length > 0) {
            ListItemGroup() {
              Repeat<WorktreeHandoffFileRowVm>(this.previewFileRows)
                .each((ri: RepeatItem<WorktreeHandoffFileRowVm>): void => {
                  ListItem() {
                    Row({ space: OrbitTokens.SPACE_XS }) {
                      Text(ri.item.file.status)
                        .attributeModifier(
                          orbitTextMono(
                            ri.item.file.has_conflict === true
                              ? this.store.palette.statusDanger
                              : this.store.palette.accentPrimary,
                            FontWeight.Bold
                          )
                        )
                        .width(24)
                      Text(ri.item.file.path)
                        .attributeModifier(orbitTextMono(this.store.palette.fgPrimary))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.CENTER)
                        .layoutWeight(1)
                      if (ri.item.file.insertions > 0) {
                        Text(`+${ri.item.file.insertions}`)
                          .attributeModifier(orbitTextMeta(this.store.palette.statusDirect))
                          .fontFeature('"tnum" 1')
                          .flexShrink(0)
                      }
                      if (ri.item.file.deletions > 0) {
                        Text(`-${ri.item.file.deletions}`)
                          .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                          .fontFeature('"tnum" 1')
                          .flexShrink(0)
                      }
                    }
                    .width('100%')
                    .padding({
                      left: OrbitTokens.SPACE_MD,
                      right: OrbitTokens.SPACE_MD,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .alignItems(VerticalAlign.Center)
                  }
                })
                .key((row: WorktreeHandoffFileRowVm): string => row.key)
                .virtualScroll({ totalCount: this.previewFileRows.length })
            }
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .clip(true)
            .divider({
              strokeWidth: OrbitTokens.HAIRLINE,
              color: this.store.palette.hairline,
              startMargin: OrbitTokens.SPACE_MD,
              endMargin: OrbitTokens.SPACE_MD
            })
          }
        }

        if (this.outcome !== null) {
          ListItem() {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Text(this.localizedOutcomeResource(this.outcome))
                .attributeModifier(orbitTextBody(this.store.palette.statusDirect, FontWeight.Medium))
                .width('100%')
              if (this.outcome.backup_ref !== undefined && this.outcome.backup_ref !== null && this.outcome.backup_ref.length > 0) {
                Text($r('app.string.handoff_backup_ref', this.outcome.backup_ref))
                  .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                  .copyOption(CopyOptions.LocalDevice)
                  .width('100%')
              }
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .backgroundColor(this.store.palette.statusDirectSoft)
            .borderRadius(OrbitTokens.RADIUS_MD)
          }
        }
      }
      .width('100%')
      .layoutWeight(1)
      .cachedCount(8)
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_MD,
        bottom: OrbitTokens.SPACE_MD
      })
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      .onWillScroll(
        (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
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

        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            if (this.executing) {
              OrbitSpinner({
                spinnerSize: 14,
                tone: 'onAccent'
              })
            }
            Text($r('app.string.handoff_execute'))
              .attributeModifier(orbitTextSubhead(this.store.palette.onAccent, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
          .backgroundColor(this.store.palette.accentPrimaryFill)
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .layoutWeight(2)
          .enabled(this.canExecute)
          .onClick((): void => {
            this.confirmOrRunExecute();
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
