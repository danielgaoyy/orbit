import {
  QuestionItemDto,
  RouterRecommendationDto,
  formatPermissionDecisionLabel,
  nonBlankPath,
  stripWorkspacePrefix
} from '../../model/OrbitTypes';
import {
  OrbitTimelineItemModel,
  PermissionDiffPreviewData,
  PermissionDiffPreviewLine
} from '../../model/viewmodels/OrbitStageModels';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitStageSession, OrbitStageStore } from '../../model/stores/OrbitStageStore';
import {
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputSubhead,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitIcon } from '../common/OrbitCommonControls';
import {
  OrbitCustomAnswerDraftModel,
  QuestionDraftCoordinator,
  areAllQuestionsAnswered,
  updateQuestionOptionSelection
} from './DecisionDockLogic';
import {
  QueuedDecisionCard,
  findFocusedDecisionQueueIndex
} from '../../model/OrbitDecisionFocusModel';

export {
  OrbitCustomAnswerDraftModel,
  QuestionDraftCoordinator,
  areAllQuestionsAnswered,
  updateQuestionOptionSelection
};

export {
  DecisionFocusTarget,
  QueuedDecisionCard,
  buildDecisionFocusTarget,
  findFocusedDecisionQueueIndex
} from '../../model/OrbitDecisionFocusModel';

const COLLAPSED_DIFF_PREVIEW_LINES: number = 12;

@ComponentV2
struct CustomAnswerInputRow {
  @Param draft: OrbitCustomAnswerDraftModel = new OrbitCustomAnswerDraftModel('');
  @Param showSendButton: boolean = false;
  @Param onSubmitSingle: () => void = () => {};

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      TextInput({
        placeholder: $r('app.string.decision_custom_answer_placeholder'),
        text: this.draft.text
      })
        .attributeModifier(
          orbitInputSubhead(
            this.store.palette.fgPrimary,
            this.store.palette.fgMuted,
            this.store.palette.code
          )
        )
        .height(OrbitTokens.HIT_COMPACT)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .border({
          width: OrbitTokens.HAIRLINE,
          color: this.store.palette.hairline
        })
        .layoutWeight(1)
        .onChange((val: string) => {
          this.draft.text = val;
        })
        .onSubmit(() => {
          if (this.showSendButton) {
            this.onSubmitSingle();
          }
        })

      if (this.showSendButton) {
        Button('Send')
          .attributeModifier(
            orbitButtonMeta(
              this.draft.text.trim().length > 0
                ? this.store.palette.onAccent
                : this.store.palette.fgMuted,
              this.draft.text.trim().length > 0
                ? this.store.palette.accentPrimaryFill
                : this.store.palette.subtleSurface
            )
          )
          .height(OrbitTokens.HIT_COMPACT)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .enabled(this.draft.text.trim().length > 0)
          .onClick(() => {
            this.onSubmitSingle();
          })
      }
    }
    .width('100%')
  }
}

@ComponentV2
export struct StickyDecisionDock {
  @Param scopedSession: OrbitStageSession | null = null;
  @Param scopedHostId: string = '';
  @Param scopedAgentId: string = '';
  @Param scopedCwd: string = '';

  @Local activeQueueIndex: number = 0;
  @Local sortedDecisionQueue: QueuedDecisionCard[] = [];
  @Local isPreviewExpanded: boolean = false;
  @Local isDiffExpanded: boolean = false;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  @Local private stageStore: OrbitStageStore = orbitRuntime().stageStore;

  private get effectiveHostId(): string {
    if (this.scopedSession !== null) {
      return this.scopedHostId.trim().length > 0 ? this.scopedHostId.trim() : this.scopedSession.hostId;
    }
    return this.store.selectedHostId;
  }

  private get effectiveAgentId(): string {
    if (this.scopedSession !== null) {
      return this.scopedAgentId.trim().length > 0 ? this.scopedAgentId.trim() : this.scopedSession.agentId;
    }
    return this.store.selectedAgentId;
  }

  private get effectiveCwd(): string {
    if (this.scopedSession !== null) {
      const explicit = nonBlankPath(this.scopedCwd);
      if (explicit.length > 0) {
        return explicit;
      }
      return nonBlankPath(this.scopedSession.agent?.cwd);
    }
    return nonBlankPath(this.store.activeCwd);
  }

  @Computed
  get effectiveScopeKey(): string {
    if (this.scopedSession !== null) {
      return `scoped:${this.scopedSession.key}:${this.effectiveHostId}:${this.effectiveAgentId}`;
    }
    return `global:${this.fleetStore.selectedHostId}:${this.store.selectedAgentId}`;
  }

  @Computed
  get effectiveDecisionSignal(): string {
    if (this.scopedSession !== null) {
      return `scoped:${this.scopedSession.key}:${this.scopedSession.commitRevision}:${this.scopedSession.auxRevision}:${this.scopedSession.pendingPermissions.length}:${this.scopedSession.pendingQuestions.length}`;
    }
    return `global:${this.stageStore.activeRevision}:${this.stageStore.activeAuxRevision}`;
  }

  aboutToAppear(): void {
    this.rebuildDecisionQueue();
    this.syncFocusedDecisionCard();
  }

  @Monitor(
    'store.decisionFocusRevision',
    'store.pendingFocusDecisionHostId',
    'store.pendingFocusDecisionAgentId',
    'store.pendingFocusDecisionEventKind',
    'store.pendingFocusDecisionRequestId',
    'store.pendingFocusDecisionSeq',
    'effectiveDecisionSignal'
  )
  onDecisionFocusChanged(_mon: IMonitor): void {
    this.syncFocusedDecisionCard();
  }

  private syncFocusedDecisionCard(): void {
    if (this.store.pendingFocusDecisionEventKind !== 'permission_required') {
      return;
    }
    const targetHost = this.store.pendingFocusDecisionHostId.trim();
    const targetAgent = this.store.pendingFocusDecisionAgentId.trim();
    const reqId = this.store.pendingFocusDecisionRequestId;
    const seq = this.store.pendingFocusDecisionSeq;
    // Require complete (host, agent) scope before consuming any decision-card focus.
    if (targetHost.length === 0 || targetAgent.length === 0 || (reqId.length === 0 && seq <= 0)) {
      return;
    }
    const matched = findFocusedDecisionQueueIndex(
      this.sortedDecisionQueue,
      reqId,
      seq,
      targetHost,
      targetAgent,
      this.effectiveHostId,
      this.effectiveAgentId
    );
    if (matched >= 0) {
      this.activeQueueIndex = matched;
      this.store.clearPendingDecisionFocus();
    }
  }

  @Monitor('effectiveScopeKey')
  onSessionScopeChanged(_mon: IMonitor): void {
    this.activeQueueIndex = 0;
    this.isPreviewExpanded = false;
    this.isDiffExpanded = false;
    // NEVER clear `this.store.questionDrafts` on session switch so in-flight or failed answers
    // from another session survive switching A -> B -> A (R4-10).
    this.rebuildDecisionQueue();
  }

  @Monitor('effectiveDecisionSignal')
  onPendingDecisionsChanged(_mon: IMonitor): void {
    this.rebuildDecisionQueue();
  }

  private currentScopePrefix(): string {
    return QuestionDraftCoordinator.scopePrefix(this.effectiveHostId, this.effectiveAgentId);
  }

  private rebuildDecisionQueue(): void {
    const combined: QueuedDecisionCard[] = [];
    const activeQuestionIds: Set<string> = new Set<string>();
    const scope = this.currentScopePrefix();
    const perms = this.scopedSession !== null
      ? this.scopedSession.pendingPermissions
      : this.store.pendingPermissions;
    const qs = this.scopedSession !== null
      ? this.scopedSession.pendingQuestions
      : this.store.pendingQuestions;
    for (let i = 0; i < perms.length; i++) {
      const perm = perms[i];
      combined.push({
        key: `perm_${perm.requestId.length > 0 ? perm.requestId : perm.seq}`,
        kind: 'permission',
        seq: perm.seq,
        item: perm
      });
    }
    for (let i = 0; i < qs.length; i++) {
      const q = qs[i];
      if (q.requestId.length > 0) {
        activeQuestionIds.add(q.requestId);
      }
      combined.push({
        key: `q_${q.requestId.length > 0 ? q.requestId : q.seq}`,
        kind: 'question',
        seq: q.seq,
        item: q
      });
    }
    combined.sort((a: QueuedDecisionCard, b: QueuedDecisionCard) => a.seq - b.seq);
    this.sortedDecisionQueue = combined;

    // Prune resolved non-in-flight drafts ONLY within the current scope (R4-10).
    this.store.questionDrafts.pruneResolvedInScope(scope, activeQuestionIds);
  }

  @Computed
  get activeIndex(): number {
    const total = this.sortedDecisionQueue.length;
    if (total <= 0) {
      return 0;
    }
    return Math.max(0, Math.min(this.activeQueueIndex, total - 1));
  }

  @Computed
  get activeCard(): QueuedDecisionCard | null {
    if (this.sortedDecisionQueue.length === 0) {
      return null;
    }
    return this.sortedDecisionQueue[this.activeIndex];
  }

  @Computed
  get activePermissionDiff(): PermissionDiffPreviewData | null {
    const card = this.activeCard;
    if (card === null || card.kind !== 'permission') {
      return null;
    }
    return card.item.permissionDiffPreview;
  }

  @Computed
  get visiblePermissionDiffLines(): PermissionDiffPreviewLine[] {
    const diff = this.activePermissionDiff;
    if (diff === null) {
      return [];
    }
    if (this.isDiffExpanded || diff.lines.length <= COLLAPSED_DIFF_PREVIEW_LINES) {
      return diff.lines;
    }
    return diff.lines.slice(0, COLLAPSED_DIFF_PREVIEW_LINES);
  }

  @Computed
  get activeRouterRecommendation(): RouterRecommendationDto | null {
    const card = this.activeCard;
    if (card === null || card.kind !== 'permission' || card.item.requestId.length === 0) {
      return null;
    }
    return this.store.findRouterRecommendation(
      card.item.requestId,
      this.effectiveAgentId,
      this.effectiveHostId
    );
  }

  private getOrCreateCustomDraft(reqId: string, qId: string): OrbitCustomAnswerDraftModel {
    return this.store.questionDrafts.getOrCreateCustomDraft(this.currentScopePrefix(), reqId, qId);
  }

  /**
   * Unified question submission entrypoint shared by single-question single-select quick buttons,
   * custom answer input, and multi-question forms. Delegates to `store.questionDrafts` so drafts
   * & selections survive session switches while in-flight or failed and are cleared ONLY after
   * daemon Ack confirmation succeeds (R3-10 / R4-10 / Nit 1).
   */
  private async submitQuestionAnswer(reqId: string, answers: string[][]): Promise<boolean> {
    const targetHostId = this.effectiveHostId;
    const targetAgentId = this.effectiveAgentId;
    const scope = QuestionDraftCoordinator.scopePrefix(targetHostId, targetAgentId);
    return await this.store.questionDrafts.submitAnswer(
      scope,
      reqId,
      answers,
      async (id: string, payload: string[][]): Promise<boolean> => {
        return await this.store.answerQuestion(id, payload, targetHostId, targetAgentId);
      }
    );
  }

  private optionSelectionKey(reqId: string, qId: string, opt: string): string {
    return this.store.questionDrafts.optionSelectionKey(this.currentScopePrefix(), reqId, qId, opt);
  }

  private isOptionSelected(reqId: string, qId: string, opt: string): boolean {
    return this.store.questionDrafts.isOptionSelected(this.currentScopePrefix(), reqId, qId, opt);
  }

  private selectOption(reqId: string, q: QuestionItemDto, opt: string): void {
    this.store.questionDrafts.selectOption(this.currentScopePrefix(), reqId, q, opt);
    this.store.triggerHapticPreset('selection');
  }

  private canSubmitQuestionForm(req: OrbitTimelineItemModel): boolean {
    return this.store.questionDrafts.canSubmitQuestionForm(
      this.currentScopePrefix(),
      req.requestId,
      req.questions
    );
  }

  private permissionTargetPreview(item: OrbitTimelineItemModel): string {
    if (item.detail !== null) {
      if (item.detail.kind === 'shell' && (item.detail.command ?? '').length > 0) {
        return `$ ${item.detail.command ?? ''}`;
      }
      if ((item.detail.path ?? '').length > 0) {
        return item.detail.path ?? '';
      }
      if ((item.detail.tool_name ?? '').length > 0) {
        return item.detail.tool_name ?? '';
      }
    }
    return item.title.length > 0 ? item.title : 'Tool execution requires approval';
  }

  private submitSingleCustomAnswer(reqId: string, qId: string): void {
    const draft = this.getOrCreateCustomDraft(reqId, qId);
    const custom = draft.text.trim();
    if (reqId.length === 0 || custom.length === 0) {
      return;
    }
    void this.submitQuestionAnswer(reqId, [[custom]]);
  }

  private submitQuestionForm(req: OrbitTimelineItemModel): void {
    const matrix = this.store.questionDrafts.buildFormAnswers(
      this.currentScopePrefix(),
      req.requestId,
      req.questions
    );
    if (matrix === null) {
      return;
    }
    void this.submitQuestionAnswer(req.requestId, matrix);
  }

  @Builder
  private renderQueueStepper(currentIdx: number, total: number) {
    if (total > 1) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        Row() {
          Text(`${currentIdx + 1} of ${total}`)
            .attributeModifier(orbitTextMono(this.store.palette.fgSecondary, FontWeight.Medium))
        }
        .constraintSize({ minHeight: 28 })
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
        .backgroundColor(this.store.palette.subtleSurface)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .alignItems(VerticalAlign.Center)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_chevron_left'),
            iconSize: 14,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.a11y_prev_decision'))
        .onClick(() => {
          this.activeQueueIndex = (currentIdx - 1 + total) % total;
          this.isPreviewExpanded = false;
          this.isDiffExpanded = false;
          this.store.triggerHapticPreset('selection');
        })

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_chevron_right'),
            iconSize: 14,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.a11y_next_decision'))
        .onClick(() => {
          this.activeQueueIndex = (currentIdx + 1) % total;
          this.isPreviewExpanded = false;
          this.isDiffExpanded = false;
          this.store.triggerHapticPreset('selection');
        })
      }
      .alignItems(VerticalAlign.Center)
    }
  }

  private permissionHeaderIcon(perm: OrbitTimelineItemModel): Resource {
    const key = `${perm.kind} ${perm.title}`.toLowerCase();
    if (key.includes('bash') || key.includes('shell') || key.includes('command') || key.includes('exec')) {
      return $r('app.media.ic_lucide_terminal');
    }
    if (key.includes('edit') || key.includes('write') || key.includes('patch') || key.includes('file')) {
      return $r('app.media.ic_lucide_file_pen_line');
    }
    if (key.includes('read') || key.includes('view')) {
      return $r('app.media.ic_lucide_file_text');
    }
    if (key.includes('search') || key.includes('grep') || key.includes('glob')) {
      return $r('app.media.ic_lucide_search');
    }
    if (key.includes('agent') || key.includes('subagent')) {
      return $r('app.media.ic_lucide_bot');
    }
    return $r('app.media.ic_lucide_shield');
  }

  @Builder
  private renderPermissionDiffPreview(diff: PermissionDiffPreviewData) {
    Column({ space: OrbitTokens.SPACE_XS }) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_file_diff'),
          iconSize: 12,
          iconColor: this.store.palette.iconSecondary
        })
        Text(
          diff.filePath.length > 0
            ? stripWorkspacePrefix(diff.filePath, this.effectiveCwd)
            : 'Proposed Diff'
        )
          .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        Button('Git', { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft)
          )
          .height(24)
          .padding({ left: 8, right: 8 })
          .onClick(() => {
            this.store.openGitInspector(
              diff.filePath,
              this.scopedSession !== null ? this.effectiveCwd : undefined,
              this.scopedSession !== null ? this.effectiveHostId : undefined
            );
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Column({ space: OrbitTokens.SPACE_MICRO }) {
        ForEach(
          this.visiblePermissionDiffLines,
          (ln: PermissionDiffPreviewLine) => {
            Text(ln.text)
              .attributeModifier(
                orbitTextMono(
                  ln.kind === 'added'
                    ? this.store.palette.statusDirect
                    : ln.kind === 'removed'
                      ? this.store.palette.statusDanger
                      : ln.kind === 'hunk'
                        ? this.store.palette.fgMuted
                        : this.store.palette.fgSecondary
                )
              )
              .width('100%')
              .backgroundColor(
                ln.kind === 'added'
                  ? this.store.palette.diffAddedBg
                  : ln.kind === 'removed'
                    ? this.store.palette.diffRemovedBg
                    : Color.Transparent
              )
              .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          },
          (ln: PermissionDiffPreviewLine): string => ln.key
        )
      }
      .width('100%')

      if (diff.totalLines > COLLAPSED_DIFF_PREVIEW_LINES) {
        Text(
          this.isDiffExpanded
            ? 'Collapse diff preview'
            : `Show all ${diff.totalLines} diff lines`
        )
          .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Medium))
          .padding({ top: OrbitTokens.SPACE_XS })
          .onClick(() => {
            OrbitTheme.animateDisclosure(
              this.getUIContext(),
              this.store.shellStore.reducedMotion,
              () => {
                this.isDiffExpanded = !this.isDiffExpanded;
              }
            );
            this.store.triggerHapticPreset('selection');
          })
      }
    }
    .width('100%')
    .padding(OrbitTokens.SPACE_SM)
    .backgroundColor(this.store.palette.code)
    .borderRadius(OrbitTokens.RADIUS_SM)
    .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
    .alignItems(HorizontalAlign.Start)
    .clip(true)
  }

  @Builder
  private renderRecommendationBanner(perm: OrbitTimelineItemModel) {
    if (this.activeRouterRecommendation !== null) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_shield_check'),
          iconSize: 13,
          iconColor:
            this.activeRouterRecommendation.decision.toLowerCase().indexOf('deny') >= 0
              ? this.store.palette.statusDanger
              : this.store.palette.statusDirect
        })
        Column({ space: 2 }) {
          Text(`Router recommends: ${formatPermissionDecisionLabel(this.activeRouterRecommendation.decision)}`)
            .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
          if (this.activeRouterRecommendation.reason.trim().length > 0) {
            Text(this.activeRouterRecommendation.reason.trim())
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .backgroundColor(
        this.activeRouterRecommendation.decision.toLowerCase().indexOf('deny') >= 0
          ? this.store.palette.statusDangerSoft
          : this.store.palette.statusDirectSoft
      )
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      .alignItems(VerticalAlign.Top)
    } else if (perm.guardianAssessment !== null) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_shield_alert'),
          iconSize: 13,
          iconColor:
            perm.guardianAssessment.risk_level === 'high'
              ? this.store.palette.statusDanger
              : perm.guardianAssessment.risk_level === 'medium'
                ? this.store.palette.statusWarning
                : this.store.palette.statusDirect
        })
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          Text(`Guardian · ${perm.guardianAssessment.risk_level} risk (${perm.guardianAssessment.decision})`)
            .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
          if (perm.guardianAssessment.reason.trim().length > 0) {
            Text(perm.guardianAssessment.reason.trim())
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .backgroundColor(this.store.palette.recessed)
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      .alignItems(VerticalAlign.Top)
    }
  }

  @Builder
  private renderQuestionOptionsList(reqId: string, qItem: OrbitTimelineItemModel, q: QuestionItemDto) {
    Column({ space: OrbitTokens.SPACE_XS }) {
      ForEach(
        q.options,
        (opt: string) => {
          Button({ type: ButtonType.Normal, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              if (q.is_multi_select) {
                Checkbox({ name: this.optionSelectionKey(reqId, q.id, opt) })
                  .select(this.isOptionSelected(reqId, q.id, opt))
                  .selectedColor(this.store.palette.accentPrimaryFill)
                  .width(18)
                  .height(18)
                  .hitTestBehavior(HitTestMode.None)
              } else {
                Radio({ value: opt, group: `${this.currentScopePrefix()}::${reqId}::${q.id}` })
                  .checked(this.isOptionSelected(reqId, q.id, opt))
                  .width(18)
                  .height(18)
                  .hitTestBehavior(HitTestMode.None)
              }

              Text(opt)
                .attributeModifier(
                  orbitTextSubhead(
                    this.isOptionSelected(reqId, q.id, opt)
                      ? this.store.palette.accentPrimary
                      : this.store.palette.fgPrimary,
                    FontWeight.Normal
                  )
                )
                .textAlign(TextAlign.Start)
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .backgroundColor(
            this.isOptionSelected(reqId, q.id, opt)
              ? this.store.palette.accentPrimarySoft
              : this.store.palette.subtleSurface
          )
          .borderRadius(OrbitTokens.RADIUS_MD)
          .border({
            width: OrbitTokens.HAIRLINE,
            color: this.isOptionSelected(reqId, q.id, opt)
              ? this.store.palette.accentPrimary
              : this.store.palette.hairline
          })
          .onClick(() => {
            if (reqId.length === 0) {
              return;
            }
            if (!q.is_multi_select && qItem.questions.length === 1) {
              void this.submitQuestionAnswer(reqId, [[opt]]);
            } else {
              this.selectOption(reqId, q, opt);
            }
          })
        },
        (opt: string): string => `${q.id}_${opt}`
      )
    }
    .width('100%')
  }

  @Builder
  private renderPermissionCard(perm: OrbitTimelineItemModel, currentIdx: number, total: number) {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Row()
          .width(OrbitTokens.DOT_SIZE)
          .height(OrbitTokens.DOT_SIZE)
          .borderRadius(3)
          .backgroundColor(this.store.palette.statusWarning)

        OrbitIcon({
          icon: this.permissionHeaderIcon(perm),
          iconSize: 13,
          iconColor: this.store.palette.statusWarning
        })

        Text(perm.title.length > 0 ? perm.title : 'Approval Required')
          .attributeModifier(orbitTextSubhead(this.store.palette.statusWarning, FontWeight.Bold))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        this.renderQueueStepper(currentIdx, total)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      this.renderRecommendationBanner(perm)

      if (this.activePermissionDiff !== null) {
        this.renderPermissionDiffPreview(this.activePermissionDiff)
      } else {
        Column({ space: 4 }) {
          Text(this.permissionTargetPreview(perm))
            .attributeModifier(orbitTextMono(this.store.palette.fgPrimary))
            .copyOption(CopyOptions.LocalDevice)
            .width('100%')
            .maxLines(this.isPreviewExpanded ? 24 : 3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          if (this.permissionTargetPreview(perm).length > 100) {
            Text(this.isPreviewExpanded ? 'Show less' : 'Tap to inspect full command')
              .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Medium))
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(OrbitTokens.SPACE_SM)
        .backgroundColor(this.store.palette.code)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .clip(true)
        .onClick(() => {
          if (this.permissionTargetPreview(perm).length > 100) {
            OrbitTheme.animateDisclosure(
              this.getUIContext(),
              this.store.shellStore.reducedMotion,
              () => {
                this.isPreviewExpanded = !this.isPreviewExpanded;
              }
            );
            this.store.triggerHapticPreset('selection');
          }
        })
      }

      Row({ space: OrbitTokens.SPACE_SM }) {
        ForEach(
          perm.allowedDecisions.length > 0
            ? perm.allowedDecisions
            : ['allow', 'allow_always', 'deny'],
          (dec: string) => {
            Button(formatPermissionDecisionLabel(dec))
              .attributeModifier(
                orbitButtonSubhead(
                  dec.toLowerCase().indexOf('deny') >= 0
                    ? this.store.palette.statusDanger
                    : dec.toLowerCase().indexOf('always') >= 0 ||
                        dec.toLowerCase().indexOf('session') >= 0
                      ? this.store.palette.fgPrimary
                      : this.store.palette.onAccent,
                  dec.toLowerCase().indexOf('deny') >= 0
                    ? this.store.palette.statusDangerSoft
                    : dec.toLowerCase().indexOf('always') >= 0 ||
                        dec.toLowerCase().indexOf('session') >= 0
                      ? this.store.palette.subtleSurface
                      : this.store.palette.accentPrimaryFill
                )
              )
              .height(OrbitTokens.HIT_MIN)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .layoutWeight(1)
              .onClick(() => {
                if (perm.requestId.length > 0) {
                  this.store.resolvePermission(
                    perm.requestId,
                    dec,
                    this.scopedSession !== null ? this.effectiveHostId : undefined,
                    this.scopedSession !== null ? this.effectiveAgentId : undefined
                  );
                }
              })
          },
          (dec: string): string => `${perm.requestId.length > 0 ? perm.requestId : perm.seq}_${dec}`
        )
      }
      .width('100%')
    }
    .width('100%')
    .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
    .padding(OrbitTokens.SPACE_MD)
    .borderRadius(OrbitTokens.RADIUS_XL)
    .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
  }

  @Builder
  private renderQuestionCard(qItem: OrbitTimelineItemModel, currentIdx: number, total: number) {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Row()
          .width(OrbitTokens.DOT_SIZE)
          .height(OrbitTokens.DOT_SIZE)
          .borderRadius(3)
          .backgroundColor(this.store.palette.statusWarning)

        OrbitIcon({
          icon: $r('app.media.ic_lucide_message_circle_question'),
          iconSize: 13,
          iconColor: this.store.palette.statusWarning
        })

        Text(
          (qItem.questions.length > 0 &&
            qItem.questions[0].header !== null &&
            qItem.questions[0].header.length > 0)
            ? qItem.questions[0].header
            : 'Question Required'
        )
          .attributeModifier(orbitTextSubhead(this.store.palette.statusWarning, FontWeight.Bold))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        this.renderQueueStepper(currentIdx, total)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      ForEach(
        qItem.questions,
        (q: QuestionItemDto, qIdx: number) => {
          Column({ space: OrbitTokens.SPACE_SM }) {
            if (qIdx > 0 && q.header !== null && q.header.length > 0) {
              Text(q.header.toUpperCase())
                .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Bold))
            }

            Text(q.question)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
              .width('100%')

            if (q.options.length <= 6) {
              this.renderQuestionOptionsList(qItem.requestId, qItem, q)
            } else {
              Scroll() {
                this.renderQuestionOptionsList(qItem.requestId, qItem, q)
              }
              .align(Alignment.TopStart)
              .constraintSize({ maxHeight: 224 })
              .scrollBar(BarState.Auto)
              .width('100%')
            }

            CustomAnswerInputRow({
              draft: this.getOrCreateCustomDraft(qItem.requestId, q.id),
              showSendButton: !q.is_multi_select && qItem.questions.length === 1,
              onSubmitSingle: () => {
                this.submitSingleCustomAnswer(qItem.requestId, q.id);
              }
            })

            if (q.is_multi_select && qItem.questions.length === 1) {
              Button('Submit Selection')
                .attributeModifier(
                  orbitButtonSubhead(
                    this.canSubmitQuestionForm(qItem)
                      ? this.store.palette.onAccent
                      : this.store.palette.fgMuted,
                    this.canSubmitQuestionForm(qItem)
                      ? this.store.palette.accentPrimaryFill
                      : this.store.palette.subtleSurface
                  )
                )
                .height(OrbitTokens.HIT_MIN)
                .width('100%')
                .borderRadius(OrbitTokens.RADIUS_MD)
                .enabled(this.canSubmitQuestionForm(qItem))
                .onClick(() => {
                  this.submitQuestionForm(qItem);
                })
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
        },
        (q: QuestionItemDto): string => q.id
      )

      if (qItem.questions.length > 1) {
        Button('Submit Answers')
          .attributeModifier(
            orbitButtonSubhead(
              this.canSubmitQuestionForm(qItem)
                ? this.store.palette.onAccent
                : this.store.palette.fgMuted,
              this.canSubmitQuestionForm(qItem)
                ? this.store.palette.accentPrimaryFill
                : this.store.palette.subtleSurface
            )
          )
          .height(OrbitTokens.HIT_MIN)
          .width('100%')
          .borderRadius(OrbitTokens.RADIUS_MD)
          .enabled(this.canSubmitQuestionForm(qItem))
          .onClick(() => {
            this.submitQuestionForm(qItem);
          })
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
    .padding(OrbitTokens.SPACE_MD)
    .borderRadius(OrbitTokens.RADIUS_XL)
    .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
  }

  build() {
    if (this.activeCard !== null) {
      Column() {
        if (this.activeCard.kind === 'permission') {
          this.renderPermissionCard(
            this.activeCard.item,
            this.activeIndex,
            this.sortedDecisionQueue.length
          )
        } else {
          this.renderQuestionCard(
            this.activeCard.item,
            this.activeIndex,
            this.sortedDecisionQueue.length
          )
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_XS
      })
    }
  }
}
