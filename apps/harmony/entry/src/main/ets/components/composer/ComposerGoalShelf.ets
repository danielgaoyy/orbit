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
import { OrbitIcon, OrbitSpinner } from '../common/OrbitCommonControls';
import {
  GOAL_SUCCEEDED_AUTO_DISMISS_MS,
  GoalCriteriaCounts,
  GoalShelfState,
  GoalTailTurnSnapshot,
  countGoalCriteria,
  createInitialGoalShelfState,
  detectNewTurnAppendedForScope,
  formatGoalDuration,
  reconcileGoalShelf,
  resolveGoalElapsedSecs
} from './ComposerGoalShelfModel';

@ComponentV2
export struct ComposerGoalShelf {
  @Local private shelfState: GoalShelfState = createInitialGoalShelfState();
  @Local private editing: boolean = false;
  @Local private editHostId: string = '';
  @Local private editAgentId: string = '';
  @Local private editGoalId: string = '';
  @Local private editObjective: string = '';
  @Local private editCriteriaText: string = '';
  @Local private savingEdit: boolean = false;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  @Local private stageStore: OrbitStageStore = OrbitHarmonyStore.getInstance().stageStore;

  private autoDismissTimerId: number = -1;
  private lastTailTurn: GoalTailTurnSnapshot | null = null;
  private editGeneration: number = 0;

  aboutToAppear(): void {
    this.lastTailTurn = this.captureTailTurnSnapshot();
    this.syncGoalShelf(false);
  }

  aboutToDisappear(): void {
    this.clearAutoDismissTimer();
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

  private cancelEditing(): void {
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
    this.cancelEditing();
    this.clearAutoDismissTimer();
    this.shelfState = createInitialGoalShelfState();
    this.lastTailTurn = this.captureTailTurnSnapshot();
    this.syncGoalShelf(false);
  }

  @Monitor('store.goalRuns', 'store.dismissedGoalIds')
  onGoalInputsChanged(_mon: IMonitor): void {
    this.syncGoalShelf(false);
  }

  @Monitor('stageStore.activeRevision')
  onStageRevisionChanged(_mon: IMonitor): void {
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
      !state.expanded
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
    const nextExpanded = !this.shelfState.expanded;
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
          this.cancelEditing();
        }
      }
    );
    if (!nextExpanded) {
      this.scheduleAutoDismissIfNeeded(Date.now());
    } else {
      this.clearAutoDismissTimer();
    }
    this.store.triggerHapticPreset('selection');
  }

  private dismissCurrentGoal(): void {
    const goal = this.shelfState.visibleGoal;
    if (goal === null) {
      return;
    }
    this.clearAutoDismissTimer();
    this.cancelEditing();
    this.store.dismissGoalInShelf(goal.goal_id);
    this.shelfState = createInitialGoalShelfState();
    this.store.triggerHapticPreset('selection');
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
      this.cancelEditing();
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
                this.cancelEditing();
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
                Button($r('app.string.action_resume'), { type: ButtonType.Capsule, stateEffect: true })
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
                  .onClick((): void => {
                    void this.store.controlGoalRun(goal.goal_id, 'resume');
                  })
              } else {
                Button($r('app.string.action_pause'), { type: ButtonType.Capsule, stateEffect: true })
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
                  .onClick((): void => {
                    void this.store.controlGoalRun(goal.goal_id, 'pause');
                  })
              }

              Button($r('app.string.action_stop'), { type: ButtonType.Capsule, stateEffect: true })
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
                .onClick((): void => {
                  void this.store.controlGoalRun(goal.goal_id, 'cancel');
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
    .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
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
                icon: $r('app.media.ic_lucide_target'),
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
                  this.store.liveClockSec * 1000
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
              .rotate({ angle: this.shelfState.expanded ? 180 : 0 })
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

        if (this.shelfState.expanded) {
          this.renderGoalBody(this.shelfState.visibleGoal)
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .borderRadius(OrbitTokens.RADIUS_LG)
      .clip(true)
      .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
    }
  }
}
