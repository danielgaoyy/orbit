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
  OrbitTokens,
  orbitButtonMeta,
  orbitInputSubhead,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitIcon, OrbitSpinner } from '../common/OrbitCommonControls';
import {
  GOAL_SUCCEEDED_AUTO_DISMISS_MS,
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

  private statusDotColor(status: string): ResourceColor {
    if (status === 'succeeded') {
      return this.store.palette.statusDirect;
    }
    if (status === 'paused') {
      return this.store.palette.statusWarning;
    }
    return this.store.palette.accentPrimary;
  }

  private statusLabel(status: string): string {
    if (status === 'verifying') {
      return 'Verifying';
    }
    if (status === 'paused') {
      return 'Paused';
    }
    if (status === 'succeeded') {
      return 'Goal Complete';
    }
    return 'Goal';
  }

  @Builder
  private renderGoalBody(goal: GoalRunRecordDto) {
    Column({ space: OrbitTokens.SPACE_SM }) {
      if (this.isEditingCurrentGoal(goal)) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Text('Objective')
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
          TextInput({ text: this.editObjective, placeholder: 'Goal objective' })
            .attributeModifier(
              orbitInputSubhead(
                this.store.palette.fgPrimary,
                this.store.palette.fgMuted,
                this.store.palette.code
              )
            )
            .height(OrbitTokens.CONTROL_SM)
            .borderRadius(OrbitTokens.RADIUS_SM)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .onChange((val: string) => {
              this.editObjective = val;
            })

          Text('Criteria (one per line)')
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
          TextArea({ text: this.editCriteriaText, placeholder: 'Acceptance criteria…' })
            .fontSize(OrbitTokens.FONT_META)
            .fontColor(this.store.palette.fgPrimary)
            .backgroundColor(this.store.palette.code)
            .borderRadius(OrbitTokens.RADIUS_SM)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .constraintSize({ minHeight: 60, maxHeight: 112 })
            .padding(OrbitTokens.SPACE_XS)
            .onChange((val: string) => {
              this.editCriteriaText = val;
            })

          Row({ space: OrbitTokens.SPACE_XS }) {
            Blank()
            Button('Cancel', { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface)
              )
              .height(OrbitTokens.CONTROL_PILL_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .onClick(() => {
                this.cancelEditing();
              })
            Button(this.savingEdit ? 'Saving…' : 'Save', { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
              )
              .height(OrbitTokens.CONTROL_PILL_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .enabled(!this.savingEdit && this.editObjective.trim().length > 0)
              .onClick(() => {
                void this.saveGoalEdits(goal);
              })
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      } else {
        Text(goal.objective)
          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
          .width('100%')

        if (goal.criteria.length > 0) {
          Column({ space: 4 }) {
            ForEach(
              goal.criteria,
              (crit: GoalCriterionDto) => {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  OrbitIcon({
                    icon: crit.passed
                      ? $r('app.media.ic_lucide_circle_check')
                      : $r('app.media.ic_lucide_circle'),
                    iconSize: 13,
                    iconColor: crit.passed
                      ? this.store.palette.statusDirect
                      : this.store.palette.fgMuted
                  })
                  Text(crit.label)
                    .attributeModifier(
                      orbitTextMeta(
                        crit.passed
                          ? this.store.palette.fgMuted
                          : this.store.palette.fgPrimary
                      )
                    )
                    .layoutWeight(1)
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)
              },
              (crit: GoalCriterionDto): string => `gc_${crit.id}_${crit.passed}`
            )
          }
          .width('100%')
        }

        if (goal.status !== 'succeeded') {
          Row({ space: OrbitTokens.SPACE_XS }) {
            if (goal.status === 'paused') {
              Button('Resume', { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                )
                .height(OrbitTokens.CONTROL_PILL_MD)
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .onClick(() => {
                  void this.store.controlGoalRun(goal.goal_id, 'resume');
                })
            } else {
              Button('Pause', { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
                )
                .height(OrbitTokens.CONTROL_PILL_MD)
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .onClick(() => {
                  void this.store.controlGoalRun(goal.goal_id, 'pause');
                })
            }

            Button('Stop', { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft)
              )
              .height(OrbitTokens.CONTROL_PILL_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .onClick(() => {
                void this.store.controlGoalRun(goal.goal_id, 'cancel');
              })

            Button('Edit', { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface)
              )
              .height(OrbitTokens.CONTROL_PILL_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .onClick(() => {
                this.beginEditing(goal);
              })

            Blank()

            Text(`#${goal.current_iteration}/${goal.max_iterations}`)
              .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
          }
          .width('100%')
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
        // Phone compact single-line capsule header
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
            OrbitIcon({
              icon: $r('app.media.ic_lucide_circle_pause'),
              iconSize: 13,
              iconColor: this.store.palette.statusWarning
            })
          } else if (this.shelfState.visibleGoal.status === 'succeeded') {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_circle_check'),
              iconSize: 13,
              iconColor: this.store.palette.statusDirect
            })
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
                  ? this.store.palette.statusDirect
                  : this.store.palette.fgSecondary,
                FontWeight.Medium
              )
            )

          Text(this.shelfState.visibleGoal.objective)
            .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (this.shelfState.visibleGoal.criteria.length > 0) {
            Text(
              `${countGoalCriteria(this.shelfState.visibleGoal).passed}/${countGoalCriteria(this.shelfState.visibleGoal).total}`
            )
              .attributeModifier(orbitTextMono(this.store.palette.fgMuted, FontWeight.Medium))
          }

          Text(
            formatGoalDuration(
              resolveGoalElapsedSecs(
                this.shelfState.visibleGoal,
                this.store.liveClockSec * 1000
              )
            )
          )
            .attributeModifier(orbitTextMono(this.store.palette.fgMuted))

          OrbitIcon({
            icon: $r('app.media.ic_lucide_chevron_down'),
            iconSize: 11,
            iconColor: this.store.palette.fgMuted
          })
            .rotate({ angle: this.shelfState.expanded ? 180 : 0 })
            .animation(
              OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.store.shellStore.reducedMotion)
            )

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_x'),
              iconSize: 11,
              iconColor: this.store.palette.iconSecondary
            })
          }
          .width(OrbitTokens.CONTROL_PILL_SM)
          .height(OrbitTokens.CONTROL_PILL_SM)
          .padding(0)
          .backgroundColor(Color.Transparent)
          .accessibilityText('Dismiss goal shelf')
          .onClick(() => {
            this.dismissCurrentGoal();
          })
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_XS })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.toggleExpanded();
        })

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
