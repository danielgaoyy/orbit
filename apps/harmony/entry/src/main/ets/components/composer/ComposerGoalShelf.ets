import { LengthMetrics } from '@kit.ArkUI';
import {
  GoalCriterionDto,
  GoalRunRecordDto,
  UpdateGoalRunRequestDto
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitStageStore } from '../../model/stores/OrbitStageStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitButtonMeta,
  orbitInputSubhead,
  orbitInteractiveRowBg,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitIcon, OrbitSpinner, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';
import {
  GOAL_SUCCEEDED_AUTO_DISMISS_MS,
  GoalCriteriaCounts,
  GoalShelfState,
  GoalTailTurnSnapshot,
  countGoalCriteria,
  createInitialGoalShelfState,
  detectNewTurnAppendedForScope,
  formatGoalDuration,
  hasGoalVerifyExitCode,
  hasVisibleGoalPauseReason,
  reconcileGoalShelf,
  resolveGoalElapsedSecs,
  shouldConfirmGoalDismiss
} from './ComposerGoalShelfModel';

const GOAL_BODY_NESTED_SCROLL: NestedScrollOptions = {
  scrollForward: NestedScrollMode.SELF_FIRST,
  scrollBackward: NestedScrollMode.SELF_FIRST
};

@ComponentV2
export struct ComposerGoalShelf {
  @Param forceCollapsed: boolean = false;
  @Param collapseRequestSeq: number = 0;
  @Event onExpandedChange: (expanded: boolean) => void = (_expanded: boolean): void => {};

  @Local private shelfState: GoalShelfState = createInitialGoalShelfState();
  @Local private editing: boolean = false;
  @Local private editHostId: string = '';
  @Local private editAgentId: string = '';
  @Local private editGoalId: string = '';
  @Local private editObjective: string = '';
  @Local private editCriteriaText: string = '';
  @Local private savingEdit: boolean = false;
  @Local private activeControlAction: string = '';
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  @Local private stageStore: OrbitStageStore = OrbitHarmonyStore.getInstance().stageStore;

  private autoDismissTimerId: number = -1;
  private lastTailTurn: GoalTailTurnSnapshot | null = null;
  private editGeneration: number = 0;
  private isObjectiveFocused: boolean = false;
  private isCriteriaFocused: boolean = false;

  aboutToAppear(): void {
    this.lastTailTurn = this.captureTailTurnSnapshot();
    this.syncGoalShelf(false);
  }

  aboutToDisappear(): void {
    this.clearEditFocusGuards();
    this.clearAutoDismissTimer();
  }

  @Computed
  get isEffectivelyExpanded(): boolean {
    return !this.forceCollapsed && this.shelfState.expanded;
  }

  private clearEditFocusGuards(): void {
    if (this.isObjectiveFocused || this.isCriteriaFocused) {
      this.isObjectiveFocused = false;
      this.isCriteriaFocused = false;
      this.store.shellStore.setTextInputFocused(false);
    }
  }

  private isGoalControlBusy(goalId: string): boolean {
    return goalId.length > 0 && this.store.goalControlBusyId === goalId;
  }

  private runGoalControl(goalId: string, action: string): void {
    if (goalId.length === 0 || this.isGoalControlBusy(goalId)) {
      return;
    }
    this.activeControlAction = action;
    void this.executeGoalControl(goalId, action);
  }

  private async executeGoalControl(goalId: string, action: string): Promise<void> {
    try {
      await this.store.controlGoalRun(goalId, action);
    } finally {
      if (this.activeControlAction === action) {
        this.activeControlAction = '';
      }
    }
  }

  private confirmStopGoal(goal: GoalRunRecordDto): void {
    if (this.isGoalControlBusy(goal.goal_id)) {
      return;
    }
    const capturedGoalId: string = goal.goal_id;
    const buttons: AlertDialogButtonOptions[] = [
      {
        value: $r('app.string.action_stop'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.runGoalControl(capturedGoalId, 'cancel');
        }
      },
      {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      }
    ];
    this.getUIContext().showAlertDialog({
      title: $r('app.string.goal_stop_confirm_title'),
      message: $r('app.string.goal_stop_confirm_message'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      buttonDirection: DialogButtonDirection.VERTICAL,
      buttons: buttons
    });
  }

  @Monitor('forceCollapsed')
  onForceCollapsedChanged(_mon: IMonitor): void {
    if (this.forceCollapsed && (this.shelfState.expanded || this.editing)) {
      const wasEditing: boolean = this.editing;
      this.cancelEditing(wasEditing);
      this.shelfState = {
        visibleGoal: this.shelfState.visibleGoal,
        seenLiveActiveGoalId: this.shelfState.seenLiveActiveGoalId,
        pendingSucceededSinceMs: this.shelfState.pendingSucceededSinceMs,
        expanded: false
      };
      this.onExpandedChange(false);
      this.scheduleAutoDismissIfNeeded(Date.now());
    }
  }

  @Monitor('collapseRequestSeq')
  onCollapseRequestSeqChanged(_mon: IMonitor): void {
    if (this.collapseRequestSeq > 0 && (this.shelfState.expanded || this.editing)) {
      const wasEditing: boolean = this.editing;
      this.cancelEditing(wasEditing);
      this.shelfState = {
        visibleGoal: this.shelfState.visibleGoal,
        seenLiveActiveGoalId: this.shelfState.seenLiveActiveGoalId,
        pendingSucceededSinceMs: this.shelfState.pendingSucceededSinceMs,
        expanded: false
      };
      this.onExpandedChange(false);
      this.scheduleAutoDismissIfNeeded(Date.now());
    }
  }

  private currentScopeKey(): string {
    return `${this.store.selectedHostId}::${this.store.selectedAgentId}`;
  }

  private captureTailTurnSnapshot(): GoalTailTurnSnapshot {
    const turns = this.store.stageTurns;
    const tailKey = turns.length > 0 ? turns[turns.length - 1].turnKey : '';
    const activeSess = this.stageStore.activeSession;
    const totalCount = activeSess !== null ? activeSess.totalTurnCount : turns.length;
    return {
      scopeKey: this.currentScopeKey(),
      tailTurnKey: tailKey,
      totalTurnCount: totalCount
    };
  }

  private cancelEditing(shouldDismissKeyboard: boolean = false): void {
    this.clearEditFocusGuards();
    if (shouldDismissKeyboard) {
      dismissHarmonyKeyboard(this.getUIContext());
    }
    this.editGeneration += 1;
    this.editing = false;
    this.savingEdit = false;
    this.editHostId = '';
    this.editAgentId = '';
    this.editGoalId = '';
    this.editObjective = '';
    this.editCriteriaText = '';
  }

  @Monitor('fleetStore.selectedHostId', 'store.selectedAgentId')
  onSessionScopeChanged(_mon: IMonitor): void {
    this.cancelEditing(false);
    this.activeControlAction = '';
    this.clearAutoDismissTimer();
    this.shelfState = createInitialGoalShelfState();
    this.onExpandedChange(false);
    this.lastTailTurn = this.captureTailTurnSnapshot();
    this.syncGoalShelf(false);
  }

  @Monitor('store.goalRuns', 'store.dismissedGoalIds')
  onGoalInputsChanged(_mon: IMonitor): void {
    this.syncGoalShelf(false);
  }

  @Monitor('stageStore.activeCommitRevision')
  onStageRevisionChanged(_mon: IMonitor): void {
    if (this.shelfState.visibleGoal === null && this.store.goalRuns.length === 0) {
      return;
    }
    const nextSnap = this.captureTailTurnSnapshot();
    const newTurnStarted = detectNewTurnAppendedForScope(
      this.lastTailTurn,
      nextSnap.scopeKey,
      nextSnap.tailTurnKey,
      nextSnap.totalTurnCount
    );
    this.lastTailTurn = nextSnap;
    if (newTurnStarted) {
      this.syncGoalShelf(true);
    }
  }

  private clearAutoDismissTimer(): void {
    if (this.autoDismissTimerId !== -1) {
      clearTimeout(this.autoDismissTimerId);
      this.autoDismissTimerId = -1;
    }
  }

  private syncGoalShelf(newTurnStarted: boolean): void {
    const goal = this.store.activeSessionGoal();
    if (
      this.editing &&
      (goal === null ||
        goal.goal_id !== this.editGoalId ||
        this.store.selectedHostId !== this.editHostId ||
        this.store.selectedAgentId !== this.editAgentId)
    ) {
      this.cancelEditing();
    }
    const dismissedSet: Set<string> = new Set<string>(this.store.dismissedGoalIds);
    const nowMs = Date.now();
    const res = reconcileGoalShelf(this.shelfState, {
      goal: goal,
      nowMs: nowMs,
      dismissedGoalIds: dismissedSet,
      newTurnStarted: newTurnStarted
    });
    this.shelfState = res.state;
    this.onExpandedChange(!this.forceCollapsed && res.state.expanded);
    if (res.autoDismissGoalId !== null) {
      this.store.dismissGoalInShelf(res.autoDismissGoalId);
    }
    this.scheduleAutoDismissIfNeeded(nowMs);
  }

  private scheduleAutoDismissIfNeeded(nowMs: number): void {
    this.clearAutoDismissTimer();
    const state = this.shelfState;
    if (
      state.visibleGoal !== null &&
      state.visibleGoal.status === 'succeeded' &&
      state.pendingSucceededSinceMs !== null &&
      (!state.expanded || this.forceCollapsed)
    ) {
      const elapsed = Math.max(0, nowMs - state.pendingSucceededSinceMs);
      const remaining = Math.max(0, GOAL_SUCCEEDED_AUTO_DISMISS_MS - elapsed);
      this.autoDismissTimerId = setTimeout(() => {
        this.autoDismissTimerId = -1;
        this.syncGoalShelf(false);
      }, remaining + 20);
    }
  }

  private toggleExpanded(): void {
    if (this.forceCollapsed) {
      return;
    }
    const nextExpanded = !this.shelfState.expanded;
    if (!nextExpanded) {
      this.clearEditFocusGuards();
      dismissHarmonyKeyboard(this.getUIContext());
    }
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.store.shellStore.reducedMotion,
      () => {
        this.shelfState = {
          visibleGoal: this.shelfState.visibleGoal,
          seenLiveActiveGoalId: this.shelfState.seenLiveActiveGoalId,
          pendingSucceededSinceMs: this.shelfState.pendingSucceededSinceMs,
          expanded: nextExpanded
        };
        if (!nextExpanded) {
          this.cancelEditing(false);
        }
      }
    );
    this.onExpandedChange(nextExpanded);
    if (!nextExpanded) {
      this.scheduleAutoDismissIfNeeded(Date.now());
    } else {
      this.clearAutoDismissTimer();
    }
    this.store.triggerHapticPreset('selection');
  }

  private performDismissGoal(goalId: string, showHiddenToast: boolean): void {
    const current = this.shelfState.visibleGoal;
    const wasEditing: boolean = this.editing;
    this.clearAutoDismissTimer();
    this.cancelEditing(wasEditing);
    this.store.dismissGoalInShelf(goalId);
    if (current !== null && current.goal_id === goalId) {
      this.shelfState = createInitialGoalShelfState();
      this.onExpandedChange(false);
    }
    this.store.triggerHapticPreset('selection');
    if (showHiddenToast) {
      this.store.showToastResource($r('app.string.goal_dismiss_toast'), false);
    }
  }

  private dismissCurrentGoal(): void {
    const goal = this.shelfState.visibleGoal;
    if (goal === null) {
      return;
    }
    if (shouldConfirmGoalDismiss(goal.status)) {
      const capturedGoalId: string = goal.goal_id;
      const buttons: AlertDialogButtonOptions[] = [
        {
          value: $r('app.string.common_hide'),
          fontColor: ORBIT_COLOR.fgPrimary,
          action: (): void => {
            this.performDismissGoal(capturedGoalId, true);
          }
        },
        {
          value: $r('app.string.action_cancel'),
          fontColor: ORBIT_COLOR.fgSecondary,
          action: (): void => {}
        }
      ];
      this.getUIContext().showAlertDialog({
        title: $r('app.string.goal_dismiss_confirm_title'),
        message: $r('app.string.goal_dismiss_confirm_message'),
        autoCancel: true,
        alignment: DialogAlignment.Center,
        buttonDirection: DialogButtonDirection.VERTICAL,
        buttons: buttons
      });
      return;
    }
    this.performDismissGoal(goal.goal_id, false);
  }

  private beginEditing(goal: GoalRunRecordDto): void {
    this.editGeneration += 1;
    this.editHostId = this.store.selectedHostId;
    this.editAgentId = this.store.selectedAgentId;
    this.editGoalId = goal.goal_id;
    this.editObjective = goal.objective;
    const lines: string[] = [];
    for (let i = 0; i < goal.criteria.length; i++) {
      lines.push(goal.criteria[i].label);
    }
    this.editCriteriaText = lines.join('\n');
    this.editing = true;
    this.savingEdit = false;
    this.store.triggerHapticPreset('selection');
  }

  private isEditingCurrentGoal(goal: GoalRunRecordDto): boolean {
    return (
      this.editing &&
      this.editGoalId === goal.goal_id &&
      this.editHostId === this.store.selectedHostId &&
      this.editAgentId === this.store.selectedAgentId
    );
  }

  private async saveGoalEdits(goal: GoalRunRecordDto): Promise<void> {
    if (this.savingEdit || !this.isEditingCurrentGoal(goal)) {
      return;
    }
    const targetHostId = this.editHostId;
    const targetAgentId = this.editAgentId;
    const targetGoalId = this.editGoalId;
    const gen = this.editGeneration;
    if (targetHostId.length === 0 || targetGoalId.length === 0) {
      return;
    }
    const cleanObjective = this.editObjective.trim();
    if (cleanObjective.length === 0) {
      return;
    }
    const rawLines = this.editCriteriaText.split('\n');
    const cleanCriteria: string[] = [];
    for (let i = 0; i < rawLines.length; i++) {
      const line = rawLines[i].trim();
      if (line.length > 0) {
        cleanCriteria.push(line);
      }
    }
    this.clearEditFocusGuards();
    dismissHarmonyKeyboard(this.getUIContext());
    this.savingEdit = true;
    // Always send explicit array (`[]` when cleared) so daemon actually clears criteria instead of treating `null` as unchanged.
    const req: UpdateGoalRunRequestDto = {
      host_id: targetHostId,
      goal_id: targetGoalId,
      objective: cleanObjective,
      criteria: cleanCriteria
    };
    const ok = await this.store.updateGoalRun(req);
    if (
      gen !== this.editGeneration ||
      this.store.selectedHostId !== targetHostId ||
      this.store.selectedAgentId !== targetAgentId
    ) {
      return;
    }
    this.savingEdit = false;
    if (ok) {
      this.cancelEditing(true);
    }
  }

  @Computed
  get visibleCriteria(): GoalCriterionDto[] {
    const goal = this.shelfState.visibleGoal;
    return goal !== null ? goal.criteria : [];
  }

  @Computed
  get criteriaCounts(): GoalCriteriaCounts {
    const goal = this.shelfState.visibleGoal;
    if (goal === null) {
      return { passed: 0, total: 0 };
    }
    return countGoalCriteria(goal);
  }

  private statusDotColor(status: string): ResourceColor {
    if (status === 'succeeded') {
      return ORBIT_COLOR.statusDirect;
    }
    if (status === 'paused') {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.accentPrimary;
  }

  private statusLabel(status: string): ResourceStr {
    if (status === 'verifying') {
      return $r('app.string.automations_status_verifying');
    }
    if (status === 'paused') {
      return $r('app.string.automations_status_paused');
    }
    if (status === 'succeeded') {
      return $r('app.string.goal_shelf_status_complete');
    }
    return $r('app.string.automations_detail_goal');
  }

  @Builder
  private renderGoalBody(goal: GoalRunRecordDto) {
    Column({ space: OrbitTokens.SPACE_SM }) {
      if (this.isEditingCurrentGoal(goal)) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.automations_field_objective'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          TextInput({
            text: this.editObjective,
            placeholder: $r('app.string.automations_ph_goal_objective')
          })
            .attributeModifier(
              orbitInputSubhead(
                ORBIT_COLOR.fgPrimary,
                ORBIT_COLOR.fgMuted,
                ORBIT_COLOR.code
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_SM,
              bottom: OrbitTokens.SPACE_SM
            })
            .borderRadius(OrbitTokens.RADIUS_SM)
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .enabled(!this.savingEdit)
            .onFocus((): void => {
              this.isObjectiveFocused = true;
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.isObjectiveFocused = false;
              if (!this.isCriteriaFocused) {
                this.store.shellStore.setTextInputFocused(false);
              }
            })
            .onChange((val: string): void => {
              this.editObjective = val;
            })

          Text($r('app.string.goal_shelf_criteria_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          TextArea({
            text: this.editCriteriaText,
            placeholder: $r('app.string.goal_shelf_criteria_placeholder')
          })
            .fontSize(OrbitTokens.FONT_META)
            .fontColor(ORBIT_COLOR.fgPrimary)
            .placeholderColor(ORBIT_COLOR.fgMuted)
            .placeholderFont({ size: OrbitTokens.FONT_META })
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .backgroundColor(ORBIT_COLOR.code)
            .borderRadius(OrbitTokens.RADIUS_SM)
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .constraintSize({ minHeight: 60, maxHeight: 112 })
            .padding(OrbitTokens.SPACE_XS)
            .enabled(!this.savingEdit)
            .onFocus((): void => {
              this.isCriteriaFocused = true;
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.isCriteriaFocused = false;
              if (!this.isObjectiveFocused) {
                this.store.shellStore.setTextInputFocused(false);
              }
            })
            .onChange((val: string): void => {
              this.editCriteriaText = val;
            })

          Row({ space: OrbitTokens.SPACE_XS }) {
            Blank()
            Button($r('app.string.common_cancel'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
              )
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
              .responseRegion({ x: 0, y: -4, width: '100%', height: OrbitTokens.HIT_COMPACT })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .onClick((): void => {
                this.cancelEditing(true);
              })
            Button(
              this.savingEdit ? $r('app.string.action_saving') : $r('app.string.action_save'),
              { type: ButtonType.Capsule, stateEffect: true }
            )
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
              )
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
              .responseRegion({ x: 0, y: -4, width: '100%', height: OrbitTokens.HIT_COMPACT })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .enabled(!this.savingEdit && this.editObjective.trim().length > 0)
              .onClick((): void => {
                void this.saveGoalEdits(goal);
              })
          }
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_XS })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      } else {
        Text(goal.objective)
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
          .width('100%')

        if (hasVisibleGoalPauseReason(goal)) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            SymbolGlyph($r('sys.symbol.pause_circle'))
              .fontSize(12)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.statusWarning])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
            Text((goal.pause_reason ?? '').trim())
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning))
              .layoutWeight(1)
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .backgroundColor(ORBIT_COLOR.statusWarningSoft)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .alignItems(VerticalAlign.Top)
        }

        if (hasGoalVerifyExitCode(goal)) {
          Row() {
            Text($r('app.string.goal_verify_exit_code', goal.last_verify_exit_code ?? 0))
              .attributeModifier(
                orbitTextMono(
                  goal.last_verify_exit_code === 0
                    ? ORBIT_COLOR.statusDirect
                    : ORBIT_COLOR.statusDanger,
                  FontWeight.Medium
                )
              )
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: OrbitTokens.SPACE_MICRO,
                bottom: OrbitTokens.SPACE_MICRO
              })
              .backgroundColor(
                goal.last_verify_exit_code === 0
                  ? ORBIT_COLOR.statusDirectSoft
                  : ORBIT_COLOR.statusDangerSoft
              )
              .borderRadius(OrbitTokens.RADIUS_LG)
          }
          .width('100%')
        }

        if (this.criteriaCounts.total > 0) {
          Progress({
            value: Math.min(this.criteriaCounts.passed, this.criteriaCounts.total),
            total: this.criteriaCounts.total,
            type: ProgressType.Linear
          })
            .width('100%')
            .height(3)
            .color(
              goal.status === 'succeeded' || this.criteriaCounts.passed === this.criteriaCounts.total
                ? ORBIT_COLOR.statusDirect
                : this.statusDotColor(goal.status)
            )
            .backgroundColor(ORBIT_COLOR.subtleSurface)
        }

        if (this.visibleCriteria.length > 0) {
          Column({ space: 4 }) {
            Repeat<GoalCriterionDto>(this.visibleCriteria)
              .each((ri: RepeatItem<GoalCriterionDto>) => {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  SymbolGlyph(
                    ri.item.passed
                      ? $r('sys.symbol.checkmark_circle')
                      : $r('sys.symbol.circle')
                  )
                    .fontSize(13)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([
                      ri.item.passed
                        ? ORBIT_COLOR.statusDirect
                        : ORBIT_COLOR.fgMuted
                    ])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .flexShrink(0)
                  Text(ri.item.label)
                    .attributeModifier(
                      orbitTextMeta(
                        ri.item.passed
                          ? ORBIT_COLOR.fgMuted
                          : ORBIT_COLOR.fgPrimary
                      )
                    )
                    .layoutWeight(1)
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)
              })
              .key((crit: GoalCriterionDto, idx: number): string => `gc_${idx}_${crit.id}`)
          }
          .width('100%')
        }

        if (goal.status !== 'succeeded') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Flex({
              wrap: FlexWrap.Wrap,
              alignItems: ItemAlign.Center,
              space: {
                main: LengthMetrics.vp(OrbitTokens.SPACE_XS),
                cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
              }
            }) {
              if (goal.status === 'paused') {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    if (this.isGoalControlBusy(goal.goal_id) && this.activeControlAction === 'resume') {
                      OrbitSpinner({ spinnerSize: 12, tone: 'onAccent' })
                    }
                    Text($r('app.string.action_resume'))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.onAccent, FontWeight.Medium))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(VerticalAlign.Center)
                  .justifyContent(FlexAlign.Center)
                }
                  .attributeModifier(
                    orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                  )
                  .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                  .responseRegion({ x: 0, y: -4, width: '100%', height: OrbitTokens.HIT_COMPACT })
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .opacity(this.isGoalControlBusy(goal.goal_id) ? 0.65 : 1)
                  .enabled(!this.isGoalControlBusy(goal.goal_id))
                  .onClick((): void => {
                    this.runGoalControl(goal.goal_id, 'resume');
                  })
              } else {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    if (this.isGoalControlBusy(goal.goal_id) && this.activeControlAction === 'pause') {
                      OrbitSpinner({ spinnerSize: 12, tone: 'primary' })
                    }
                    Text($r('app.string.action_pause'))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(VerticalAlign.Center)
                  .justifyContent(FlexAlign.Center)
                }
                  .attributeModifier(
                    orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                  )
                  .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                  .responseRegion({ x: 0, y: -4, width: '100%', height: OrbitTokens.HIT_COMPACT })
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .opacity(this.isGoalControlBusy(goal.goal_id) ? 0.65 : 1)
                  .enabled(!this.isGoalControlBusy(goal.goal_id))
                  .onClick((): void => {
                    this.runGoalControl(goal.goal_id, 'pause');
                  })
              }

              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  if (this.isGoalControlBusy(goal.goal_id) && this.activeControlAction === 'cancel') {
                    OrbitSpinner({ spinnerSize: 12, tone: 'warning' })
                  }
                  Text($r('app.string.action_stop'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .alignItems(VerticalAlign.Center)
                .justifyContent(FlexAlign.Center)
              }
                .attributeModifier(
                  orbitButtonMeta(ORBIT_COLOR.statusDanger, ORBIT_COLOR.statusDangerSoft)
                )
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .responseRegion({ x: 0, y: -4, width: '100%', height: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .opacity(this.isGoalControlBusy(goal.goal_id) ? 0.65 : 1)
                .enabled(!this.isGoalControlBusy(goal.goal_id))
                .onClick((): void => {
                  this.confirmStopGoal(goal);
                })

              Button($r('app.string.common_edit'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
                )
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .responseRegion({ x: 0, y: -4, width: '100%', height: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .opacity(this.isGoalControlBusy(goal.goal_id) ? 0.65 : 1)
                .enabled(!this.isGoalControlBusy(goal.goal_id))
                .onClick((): void => {
                  this.beginEditing(goal);
                })
            }
            .layoutWeight(1)

            Text(`#${goal.current_iteration}/${goal.max_iterations}`)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .flexShrink(0)
          }
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_XS })
          .alignItems(VerticalAlign.Center)
        }
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      bottom: OrbitTokens.SPACE_SM
    })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    if (this.shelfState.visibleGoal !== null) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        // Phone compact single-line capsule header: split disclosure row + sibling trailing dismiss button
        Row({ space: OrbitTokens.SPACE_XS }) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            if (
              this.shelfState.visibleGoal.status === 'running' ||
              this.shelfState.visibleGoal.status === 'verifying'
            ) {
              OrbitSpinner({
                spinnerSize: 13,
                tone: 'secondary'
              })
            } else if (this.shelfState.visibleGoal.status === 'paused') {
              SymbolGlyph($r('sys.symbol.pause_circle'))
                .fontSize(13)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.statusWarning])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
            } else if (this.shelfState.visibleGoal.status === 'succeeded') {
              SymbolGlyph($r('sys.symbol.checkmark_circle'))
                .fontSize(13)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.statusDirect])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
            } else {
              OrbitIcon({
                icon: $r('sys.symbol.dart_target'),
                iconSize: 13,
                iconColor: this.statusDotColor(this.shelfState.visibleGoal.status)
              })
            }

            Text(this.statusLabel(this.shelfState.visibleGoal.status))
              .attributeModifier(
                orbitTextMeta(
                  this.shelfState.visibleGoal.status === 'succeeded'
                    ? ORBIT_COLOR.statusDirect
                    : ORBIT_COLOR.fgSecondary,
                  FontWeight.Medium
                )
              )
              .maxLines(1)
              .flexShrink(0)

            Text(this.shelfState.visibleGoal.objective)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            if (this.criteriaCounts.total > 0) {
              Text(`${this.criteriaCounts.passed}/${this.criteriaCounts.total}`)
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                .fontFeature('"tnum" 1')
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .maxLines(1)
                .flexShrink(0)
            }

            Text(
              formatGoalDuration(
                resolveGoalElapsedSecs(
                  this.shelfState.visibleGoal,
                  (this.shelfState.visibleGoal.status === 'running' ||
                    this.shelfState.visibleGoal.status === 'verifying')
                    ? this.store.liveClockSec * 1000
                    : this.shelfState.visibleGoal.updated_at_ms
                )
              )
            )
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .flexShrink(0)

            SymbolGlyph($r('sys.symbol.chevron_down'))
              .fontSize(11)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.fgMuted])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
              .rotate({ angle: this.isEffectivelyExpanded ? 180 : 0 })
              .animation(
                OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.store.shellStore.reducedMotion)
              )
          }
          .layoutWeight(1)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_XS,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
          .hoverEffect(HoverEffect.Highlight)
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityStateDescription(
            this.isEffectivelyExpanded
              ? $r('app.string.a11y_state_expanded')
              : $r('app.string.a11y_state_collapsed')
          )
          .onClick((): void => {
            this.toggleExpanded();
          })

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.xmark'))
              .fontSize(11)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.iconSecondary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .responseRegion({
            x: -4,
            y: -4,
            width: OrbitTokens.HIT_COMPACT,
            height: OrbitTokens.HIT_COMPACT
          })
          .padding(0)
          .margin({ right: OrbitTokens.SPACE_XS })
          .backgroundColor(Color.Transparent)
          .hoverEffect(HoverEffect.Highlight)
          .flexShrink(0)
          .accessibilityText($r('app.string.goal_shelf_dismiss_a11y'))
          .onClick((): void => {
            this.dismissCurrentGoal();
          })
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .alignItems(VerticalAlign.Center)

        if (this.isEffectivelyExpanded) {
          Scroll() {
            this.renderGoalBody(this.shelfState.visibleGoal)
          }
          .align(Alignment.TopStart)
          .width('100%')
          .constraintSize({ maxHeight: this.store.keyboardHeightVp > 0 ? 132 : 210 })
          .scrollBar(BarState.Auto)
          .nestedScroll(GOAL_BODY_NESTED_SCROLL)
          .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .borderRadius(OrbitTokens.RADIUS_LG)
      .clip(true)
      .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
      .margin({ bottom: OrbitTokens.SPACE_SM })
      .onTouch((_ev: TouchEvent): void => {})
    }
  }
}
