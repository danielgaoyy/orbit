import {
  PendingPlanApprovalDto,
  QuestionItemDto,
  RouterRecommendationDto,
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
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitButtonModifier,
  OrbitInputModifier,
  OrbitTextModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputSubhead,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitSpinner, OrbitSpinnerTone, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe,
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import {
  OrbitCustomAnswerDraftModel,
  QuestionDraftCoordinator,
  areAllQuestionsAnswered,
  clearQuestionOptionSelection,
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
  clearQuestionOptionSelection,
  updateQuestionOptionSelection
};

export {
  DecisionFocusTarget,
  QueuedDecisionCard,
  buildDecisionFocusTarget,
  findFocusedDecisionQueueIndex
} from '../../model/OrbitDecisionFocusModel';

const COLLAPSED_DIFF_PREVIEW_LINES: number = 12;
const DECISION_NARROW_CARD_THRESHOLD_VP: number = 420;
const CARD_SWITCH_COOLDOWN_MS: number = 250;
const DEFAULT_ALLOWED_DECISIONS: string[] = ['allow', 'allow_always', 'deny'];
const DECISION_OPTIONS_NESTED_SCROLL: NestedScrollOptions = {
  scrollForward: NestedScrollMode.SELF_FIRST,
  scrollBackward: NestedScrollMode.SELF_FIRST
};

type OrbitDecisionTone = 'primary' | 'secondary' | 'danger';

interface OrbitDecisionActionItem {
  readonly key: string;
  readonly decision: string;
  readonly label: ResourceStr;
  readonly modifier: OrbitButtonModifier;
  readonly tone: OrbitDecisionTone;
}

interface OrbitPermissionActionLayout {
  readonly primary: OrbitDecisionActionItem | null;
  readonly rows: OrbitDecisionActionItem[][];
}

const EMPTY_PERMISSION_ACTION_LAYOUT: OrbitPermissionActionLayout = {
  primary: null,
  rows: []
};

const CUSTOM_ANSWER_INPUT_MOD: OrbitInputModifier = orbitInputSubhead(
  ORBIT_COLOR.fgPrimary,
  ORBIT_COLOR.fgMuted,
  ORBIT_COLOR.code
);
const SEND_ACTIVE_BTN_MOD: OrbitButtonModifier = orbitButtonMeta(
  ORBIT_COLOR.onAccent,
  ORBIT_COLOR.accentPrimaryFill
);
const SEND_INACTIVE_BTN_MOD: OrbitButtonModifier = orbitButtonMeta(
  ORBIT_COLOR.fgMuted,
  ORBIT_COLOR.subtleSurface
);
const SUBMIT_ACTIVE_BTN_MOD: OrbitButtonModifier = orbitButtonSubhead(
  ORBIT_COLOR.onAccent,
  ORBIT_COLOR.accentPrimaryFill
);
const SUBMIT_INACTIVE_BTN_MOD: OrbitButtonModifier = orbitButtonSubhead(
  ORBIT_COLOR.fgMuted,
  ORBIT_COLOR.subtleSurface
);
const PERM_PRIMARY_BTN_MOD: OrbitButtonModifier = orbitButtonSubhead(
  ORBIT_COLOR.onAccent,
  ORBIT_COLOR.accentPrimaryFill
);
const PERM_SECONDARY_BTN_MOD: OrbitButtonModifier = orbitButtonSubhead(
  ORBIT_COLOR.fgPrimary,
  ORBIT_COLOR.subtleSurface
);
const PERM_DANGER_BTN_MOD: OrbitButtonModifier = orbitButtonSubhead(
  ORBIT_COLOR.statusDanger,
  ORBIT_COLOR.statusDangerSoft
);
const GIT_PILL_BTN_MOD: OrbitButtonModifier = orbitButtonMeta(
  ORBIT_COLOR.accentPrimary,
  ORBIT_COLOR.accentPrimarySoft
);
const DIFF_TOGGLE_BTN_MOD: OrbitButtonModifier = orbitButtonMeta(
  ORBIT_COLOR.accentPrimary,
  Color.Transparent
);
const DIFF_ADDED_TEXT_MOD: OrbitTextModifier = orbitTextMono(ORBIT_COLOR.statusDirect);
const DIFF_REMOVED_TEXT_MOD: OrbitTextModifier = orbitTextMono(ORBIT_COLOR.statusDanger);
const DIFF_HUNK_TEXT_MOD: OrbitTextModifier = orbitTextMono(ORBIT_COLOR.fgMuted);
const DIFF_CONTEXT_TEXT_MOD: OrbitTextModifier = orbitTextMono(ORBIT_COLOR.fgSecondary);

const GIT_PILL_HIT_REGION: Rectangle = {
  x: 0,
  y: -6,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

function buildDecisionActionItem(reqKey: string, decision: string, idx: number): OrbitDecisionActionItem {
  const lower: string = decision.trim().toLowerCase();
  let tone: OrbitDecisionTone = 'primary';
  let label: ResourceStr = decision;
  if (lower.indexOf('deny') >= 0 || lower === 'reject' || lower === 'decline') {
    tone = 'danger';
    if (lower === 'deny' || lower === 'reject' || lower === 'decline') {
      label = $r('app.string.action_decline');
    }
  } else if (lower.indexOf('always') >= 0 || lower.indexOf('session') >= 0) {
    tone = 'secondary';
    if (lower === 'allow_always' || lower === 'allow_session' || lower === 'always') {
      label = $r('app.string.action_allow_session');
    }
  } else if (lower === 'allow' || lower === 'approve' || lower === 'accept') {
    label = $r('app.string.action_allow_once');
  }
  const modifier: OrbitButtonModifier =
    tone === 'danger'
      ? PERM_DANGER_BTN_MOD
      : tone === 'secondary'
        ? PERM_SECONDARY_BTN_MOD
        : PERM_PRIMARY_BTN_MOD;
  return {
    key: `${reqKey}_${idx}_${decision}`,
    decision: decision,
    label: label,
    modifier: modifier,
    tone: tone
  };
}

function chunkDecisionRows(items: OrbitDecisionActionItem[], perRow: number): OrbitDecisionActionItem[][] {
  const rows: OrbitDecisionActionItem[][] = [];
  for (let i = 0; i < items.length; i += perRow) {
    const end: number = Math.min(i + perRow, items.length);
    const row: OrbitDecisionActionItem[] = [];
    for (let j = i; j < end; j++) {
      row.push(items[j]);
    }
    rows.push(row);
  }
  return rows;
}

@ComponentV2
struct CustomAnswerInputRow {
  @Param draft: OrbitCustomAnswerDraftModel = new OrbitCustomAnswerDraftModel('');
  @Param showSendButton: boolean = false;
  @Param allowKeyboardSubmit: boolean = false;
  @Param isSubmitting: boolean = false;
  @Event onDraftTextChange: (val: string) => void = (_val: string): void => {};
  @Event onFocusChange: (focused: boolean) => void = (_focused: boolean): void => {};
  @Event onSubmitSingle: () => void = (): void => {};

  private isInputFocused: boolean = false;

  aboutToDisappear(): void {
    if (this.isInputFocused) {
      this.isInputFocused = false;
      this.onFocusChange(false);
    }
  }

  @Computed
  get canSend(): boolean {
    return !this.isSubmitting && this.draft.text.trim().length > 0;
  }

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      TextInput({
        placeholder: $r('app.string.decision_custom_answer_placeholder'),
        text: this.draft.text
      })
        .attributeModifier(CUSTOM_ANSWER_INPUT_MOD)
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_SM,
          right: OrbitTokens.SPACE_SM,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .layoutWeight(1)
        .enabled(!this.isSubmitting)
        .onFocus((): void => {
          if (!this.isInputFocused) {
            this.isInputFocused = true;
            this.onFocusChange(true);
          }
        })
        .onBlur((): void => {
          if (this.isInputFocused) {
            this.isInputFocused = false;
            this.onFocusChange(false);
          }
        })
        .onChange((val: string): void => {
          if (this.draft.text !== val) {
            this.draft.text = val;
          }
          this.onDraftTextChange(val);
        })
        .enterKeyType((this.showSendButton || this.allowKeyboardSubmit) ? EnterKeyType.Send : EnterKeyType.Done)
        .onSubmit((): void => {
          if ((this.showSendButton || this.allowKeyboardSubmit) && this.canSend) {
            this.onSubmitSingle();
          }
        })

      if (this.showSendButton) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            if (this.isSubmitting) {
              OrbitSpinner({ spinnerSize: 12, tone: 'onAccent' })
            }
            Text($r('app.string.action_send'))
              .attributeModifier(
                orbitTextMeta(
                  this.canSend || this.isSubmitting ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgMuted,
                  FontWeight.Medium
                )
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .attributeModifier(
          this.canSend || this.isSubmitting ? SEND_ACTIVE_BTN_MOD : SEND_INACTIVE_BTN_MOD
        )
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .opacity(this.isSubmitting ? 0.65 : 1)
        .enabled(this.canSend)
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            this.onSubmitSingle();
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }
}

@ComponentV2
struct DecisionQuestionOptionRow {
  @Param @Require optionLabel: string;
  @Param @Require selectionKey: string;
  @Param @Require radioGroup: string;
  @Param isMultiSelect: boolean = false;
  @Param isSelected: boolean = false;
  @Param isSubmitting: boolean = false;
  @Event onSelectOption: () => void = () => {};

  build() {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.isMultiSelect) {
          Checkbox({ name: this.selectionKey })
            .select(this.isSelected)
            .selectedColor(ORBIT_COLOR.accentPrimaryFill)
            .unselectedColor(ORBIT_COLOR.borderStrong)
            .mark({
              strokeColor: ORBIT_COLOR.onAccent,
              size: 12,
              strokeWidth: 2
            })
            .width(18)
            .height(18)
            .hitTestBehavior(HitTestMode.None)
        } else {
          Radio({ value: this.optionLabel, group: this.radioGroup })
            .checked(this.isSelected)
            .radioStyle({
              checkedBackgroundColor: ORBIT_COLOR.accentPrimaryFill,
              uncheckedBorderColor: ORBIT_COLOR.borderStrong,
              indicatorColor: ORBIT_COLOR.onAccent
            })
            .width(18)
            .height(18)
            .hitTestBehavior(HitTestMode.None)
        }

        Text(this.optionLabel)
          .attributeModifier(
            orbitTextSubhead(
              this.isSelected ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgPrimary,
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
    .backgroundColor(this.isSelected ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.subtleSurface)
    .border({
      width: this.isSelected ? OrbitTokens.HAIRLINE : 0,
      color: this.isSelected ? ORBIT_COLOR.accentPrimary : Color.Transparent,
      radius: OrbitTokens.RADIUS_SM
    })
    .borderRadius(OrbitTokens.RADIUS_SM)
    .opacity(this.isSubmitting ? 0.65 : 1)
    .enabled(!this.isSubmitting)
    .accessibilityGroup(true)
    .accessibilitySelected(this.isSelected)
    .onClick((): void => {
      guardClickAgainstDrawerSwipe((): void => {
        this.onSelectOption();
      });
    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
  }
}

@ComponentV2
struct DecisionPermissionButton {
  @Param @Require label: ResourceStr;
  @Param @Require buttonModifier: OrbitButtonModifier;
  @Param tone: OrbitDecisionTone = 'primary';
  @Param isDisabled: boolean = false;
  @Param isLoading: boolean = false;
  @Event onChoose: () => void = () => {};

  private labelColor(): ResourceColor {
    if (this.tone === 'danger') {
      return ORBIT_COLOR.statusDanger;
    }
    if (this.tone === 'secondary') {
      return ORBIT_COLOR.fgPrimary;
    }
    return ORBIT_COLOR.onAccent;
  }

  private spinnerTone(): OrbitSpinnerTone {
    if (this.tone === 'danger') {
      return 'warning';
    }
    if (this.tone === 'secondary') {
      return 'primary';
    }
    return 'onAccent';
  }

  build() {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        if (this.isLoading) {
          OrbitSpinner({ spinnerSize: 13, tone: this.spinnerTone() })
        }
        Text(this.label)
          .attributeModifier(orbitTextSubhead(this.labelColor(), FontWeight.Medium))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .minFontSize(OrbitTokens.FONT_META)
          .textAlign(TextAlign.Center)
      }
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.Center)
    }
      .attributeModifier(this.buttonModifier)
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_SM)
      .opacity(this.isDisabled ? 0.65 : 1)
      .enabled(!this.isDisabled)
      .onClick((): void => {
        guardClickAgainstDrawerSwipe((): void => {
          if (!this.isDisabled) {
            this.onChoose();
          }
        });
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
  }
}

@ComponentV2
export struct StickyDecisionDock {
  @Param scopedSession: OrbitStageSession | null = null;
  @Param scopedHostId: string = '';
  @Param scopedAgentId: string = '';
  @Param scopedCwd: string = '';
  @Param maxCardHeightVp: number = 0;

  @Local activeQueueIndex: number = 0;
  @Local sortedDecisionQueue: QueuedDecisionCard[] = [];
  @Local isPreviewExpanded: boolean = false;
  @Local isDiffExpanded: boolean = false;
  @Local private isNarrowCardWidth: boolean = false;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  @Local private stageStore: OrbitStageStore = orbitRuntime().stageStore;

  private readonly diffHScroller: Scroller = new Scroller();
  private activeCardKey: string = '';
  private activeCardChangedAtMs: number = 0;
  private focusedInputCount: number = 0;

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

  private get effectivePendingPlanApproval(): PendingPlanApprovalDto | null {
    if (this.scopedSession !== null) {
      return this.scopedSession.pendingPlanApproval;
    }
    return this.store.stagePendingPlanApproval;
  }

  @Computed
  get effectiveDecisionSignal(): string {
    const activePlan: PendingPlanApprovalDto | null = this.effectivePendingPlanApproval;
    const planReqId: string = activePlan !== null ? activePlan.request_id : '';
    if (this.scopedSession !== null) {
      return `scoped:${this.scopedSession.key}:${this.scopedSession.auxRevision}:${this.scopedSession.pendingPermissions.length}:${this.scopedSession.pendingQuestions.length}:${planReqId}`;
    }
    const activeSess = this.stageStore.activeSession;
    const permCount = activeSess !== null ? activeSess.pendingPermissions.length : 0;
    const qCount = activeSess !== null ? activeSess.pendingQuestions.length : 0;
    return `global:${this.stageStore.activeAuxRevision}:${permCount}:${qCount}:${planReqId}`;
  }

  aboutToAppear(): void {
    this.isNarrowCardWidth =
      this.store.shellStore.breakpoint === 'sm' ||
      (this.scopedSession !== null &&
        this.store.shellStore.sidePanelWidthVp < DECISION_NARROW_CARD_THRESHOLD_VP) ||
      this.store.shellStore.windowWidthVp < DECISION_NARROW_CARD_THRESHOLD_VP;
    this.rebuildDecisionQueue();
  }

  aboutToDisappear(): void {
    this.clearAllCustomInputFocus();
  }

  private handleCustomInputFocusChange(focused: boolean): void {
    if (focused) {
      this.focusedInputCount += 1;
      if (this.focusedInputCount === 1) {
        this.store.shellStore.setTextInputFocused(true);
      }
    } else if (this.focusedInputCount > 0) {
      this.focusedInputCount -= 1;
      if (this.focusedInputCount === 0) {
        this.store.shellStore.setTextInputFocused(false);
      }
    }
  }

  private clearAllCustomInputFocus(): void {
    if (this.focusedInputCount > 0) {
      this.focusedInputCount = 0;
      this.store.shellStore.setTextInputFocused(false);
    }
  }

  private isWithinCardSwitchCooldown(): boolean {
    return (
      this.activeCardChangedAtMs > 0 &&
      (Date.now() - this.activeCardChangedAtMs) < CARD_SWITCH_COOLDOWN_MS
    );
  }

  private applyResolvedActiveCard(nextIndex: number): void {
    const prevKey: string = this.activeCardKey;
    const clampedIdx: number =
      this.sortedDecisionQueue.length > 0
        ? Math.max(0, Math.min(nextIndex, this.sortedDecisionQueue.length - 1))
        : 0;
    const nextKey: string =
      this.sortedDecisionQueue.length > 0
        ? this.sortedDecisionQueue[clampedIdx].key
        : '';
    this.activeQueueIndex = clampedIdx;
    if (nextKey !== prevKey) {
      this.activeCardKey = nextKey;
      this.isPreviewExpanded = false;
      this.isDiffExpanded = false;
      this.resetDiffHorizontalScroll();
      this.activeCardChangedAtMs = nextKey.length > 0 ? Date.now() : 0;
    }
  }

  @Monitor(
    'store.decisionFocusRevision',
    'store.pendingFocusDecisionHostId',
    'store.pendingFocusDecisionAgentId',
    'store.pendingFocusDecisionEventKind',
    'store.pendingFocusDecisionRequestId',
    'store.pendingFocusDecisionSeq'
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
      this.applyResolvedActiveCard(matched);
      this.store.clearPendingDecisionFocus();
    }
  }

  @Monitor('effectiveScopeKey')
  onSessionScopeChanged(_mon: IMonitor): void {
    this.clearAllCustomInputFocus();
    this.activeQueueIndex = 0;
    this.activeCardKey = '';
    this.activeCardChangedAtMs = 0;
    this.isPreviewExpanded = false;
    this.isDiffExpanded = false;
    this.resetDiffHorizontalScroll();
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
    const activePlan: PendingPlanApprovalDto | null = this.effectivePendingPlanApproval;
    const activePlanReqId: string = activePlan !== null ? activePlan.request_id : '';
    for (let i = 0; i < perms.length; i++) {
      const perm = perms[i];
      // Defense-in-depth P0-03: plan-approval items are owned exclusively by `PlanReviewCard`.
      // `OrbitStageStore.applyPendingPermissions` strips `dto.plan_approval` on ingest; also guard
      // against matching active `pendingPlanApproval.request_id` or `plan_approval` item metadata.
      if (
        (activePlanReqId.length > 0 && perm.requestId === activePlanReqId) ||
        perm.itemType === 'plan_approval' ||
        perm.kind === 'plan_approval' ||
        (perm.detail !== null && perm.detail.kind === 'plan_approval')
      ) {
        continue;
      }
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
        // Pre-initialize drafts outside build() so @Computed readiness reads stay side-effect-free.
        this.store.questionDrafts.ensureCustomDrafts(scope, q.requestId, q.questions);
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

    let resolvedIdx: number = this.activeQueueIndex;
    if (combined.length === 0) {
      resolvedIdx = 0;
    } else if (this.activeCardKey.length > 0) {
      let foundIdx: number = -1;
      for (let i = 0; i < combined.length; i++) {
        if (combined[i].key === this.activeCardKey) {
          foundIdx = i;
          break;
        }
      }
      resolvedIdx = foundIdx >= 0
        ? foundIdx
        : Math.max(0, Math.min(this.activeQueueIndex, combined.length - 1));
    } else {
      resolvedIdx = Math.max(0, Math.min(this.activeQueueIndex, combined.length - 1));
    }
    this.applyResolvedActiveCard(resolvedIdx);

    // Prune resolved non-in-flight drafts ONLY within the current scope (R4-10).
    this.store.questionDrafts.pruneResolvedInScope(scope, activeQuestionIds);
    // Sync focus AFTER the queue includes newly arrived deep-linked decisions (H19-10).
    this.syncFocusedDecisionCard();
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

  @Computed
  get activeRouterRecommendationIsDeny(): boolean {
    const rec: RouterRecommendationDto | null = this.activeRouterRecommendation;
    if (rec === null) {
      return false;
    }
    const lower: string = rec.decision.trim().toLowerCase();
    return lower.indexOf('deny') >= 0 || lower === 'reject' || lower === 'decline';
  }

  @Computed
  get activePermissionPreview(): string {
    const card: QueuedDecisionCard | null = this.activeCard;
    if (card === null || card.kind !== 'permission') {
      return '';
    }
    return this.permissionTargetPreview(card.item);
  }

  @Computed
  get isActivePermissionPreviewExpandable(): boolean {
    const preview: string = this.activePermissionPreview;
    if (preview.length > 100) {
      return true;
    }
    return preview.indexOf('\n') >= 0 && preview.split('\n').length > 3;
  }

  @Computed
  get isActivePermissionResolving(): boolean {
    const rev: number = this.store.resolvingPermissionKeysRevision;
    if (rev < 0) {
      return false;
    }
    const card: QueuedDecisionCard | null = this.activeCard;
    if (card === null || card.kind !== 'permission' || card.item.requestId.length === 0) {
      return false;
    }
    return this.store.isPermissionResolving(
      this.effectiveHostId,
      this.effectiveAgentId,
      card.item.requestId
    );
  }

  @Computed
  get activePermissionResolvingDecision(): string {
    const rev: number = this.store.resolvingPermissionKeysRevision;
    if (rev < 0) {
      return '';
    }
    const card: QueuedDecisionCard | null = this.activeCard;
    if (card === null || card.kind !== 'permission' || card.item.requestId.length === 0) {
      return '';
    }
    return this.store.getResolvingPermissionDecision(
      this.effectiveHostId,
      this.effectiveAgentId,
      card.item.requestId
    );
  }

  private resolvePermissionBodyMaxHeight(perm: OrbitTimelineItemModel, isDiff: boolean): number {
    const kbOpen: boolean = this.store.keyboardHeightVp > 0;
    const defaultMax: number = isDiff
      ? (kbOpen ? 116 : 220)
      : (kbOpen ? 104 : 200);
    if (this.maxCardHeightVp <= 0) {
      return defaultMax;
    }
    const layout: OrbitPermissionActionLayout = this.activePermissionActionLayout;
    const actionRows: number = (layout.primary !== null ? 1 : 0) + layout.rows.length;
    const hasBanner: boolean =
      this.activeRouterRecommendation !== null || perm.guardianAssessment !== null;
    const chromeVp: number =
      96 +
      (hasBanner ? 58 : 0) +
      actionRows * 56 +
      (isDiff ? 84 : 52);
    return Math.min(defaultMax, Math.max(56, Math.floor(this.maxCardHeightVp - chromeVp)));
  }

  private resolveQuestionBodyMaxHeight(hasSubmitButton: boolean): number {
    const kbOpen: boolean = this.store.keyboardHeightVp > 0;
    const defaultMax: number = kbOpen ? 156 : 320;
    if (this.maxCardHeightVp <= 0) {
      return defaultMax;
    }
    const chromeVp: number = hasSubmitButton ? 148 : 92;
    return Math.min(defaultMax, Math.max(72, Math.floor(this.maxCardHeightVp - chromeVp)));
  }

  private resolveQuestionOptionsMaxHeight(hasSubmitButton: boolean): number {
    const kbOpen: boolean = this.store.keyboardHeightVp > 0;
    const defaultMax: number = kbOpen ? 116 : 224;
    if (this.maxCardHeightVp <= 0) {
      return defaultMax;
    }
    const bodyMax: number = this.resolveQuestionBodyMaxHeight(hasSubmitButton);
    return Math.min(defaultMax, Math.max(64, bodyMax - 76));
  }

  @Computed
  get activePermissionActionLayout(): OrbitPermissionActionLayout {
    const card: QueuedDecisionCard | null = this.activeCard;
    if (card === null || card.kind !== 'permission') {
      return EMPTY_PERMISSION_ACTION_LAYOUT;
    }
    const perm: OrbitTimelineItemModel = card.item;
    const rawDecisions: string[] =
      perm.allowedDecisions.length > 0 ? perm.allowedDecisions : DEFAULT_ALLOWED_DECISIONS;
    const reqKey: string = perm.requestId.length > 0 ? perm.requestId : `${perm.seq}`;
    const items: OrbitDecisionActionItem[] = [];
    for (let i = 0; i < rawDecisions.length; i++) {
      items.push(buildDecisionActionItem(reqKey, rawDecisions[i], i));
    }
    if (items.length >= 3 && (this.isNarrowCardWidth || items.length >= 4)) {
      let primaryIdx: number = -1;
      for (let i = 0; i < items.length; i++) {
        if (items[i].tone === 'primary') {
          primaryIdx = i;
          break;
        }
      }
      if (primaryIdx >= 0) {
        const rest: OrbitDecisionActionItem[] = [];
        for (let i = 0; i < items.length; i++) {
          if (i !== primaryIdx) {
            rest.push(items[i]);
          }
        }
        return {
          primary: items[primaryIdx],
          rows: chunkDecisionRows(rest, 2)
        };
      }
      return {
        primary: null,
        rows: chunkDecisionRows(items, 2)
      };
    }
    return {
      primary: null,
      rows: [items]
    };
  }

  @Computed
  get isActiveQuestionSubmitting(): boolean {
    const card: QueuedDecisionCard | null = this.activeCard;
    if (card === null || card.kind !== 'question' || card.item.requestId.length === 0) {
      return false;
    }
    return this.store.questionDrafts.isSubmitting(this.currentScopePrefix(), card.item.requestId);
  }

  @Computed
  get canSubmitActiveQuestion(): boolean {
    const card: QueuedDecisionCard | null = this.activeCard;
    if (card === null || card.kind !== 'question' || this.isActiveQuestionSubmitting) {
      return false;
    }
    return this.store.questionDrafts.hasAnsweredAllQuestions(
      this.currentScopePrefix(),
      card.item.requestId,
      card.item.questions
    );
  }

  private resetDiffHorizontalScroll(): void {
    try {
      this.diffHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Scroller may not be attached yet when diff preview is hidden.
    }
  }

  private updateCardWidthBucket(newArea: Area): void {
    const measuredW: number = typeof newArea.width === 'number' ? newArea.width : 0;
    if (measuredW > 0) {
      const narrow: boolean = measuredW < DECISION_NARROW_CARD_THRESHOLD_VP;
      if (narrow !== this.isNarrowCardWidth) {
        this.isNarrowCardWidth = narrow;
      }
    }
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
    this.store.questionDrafts.selectOption(this.currentScopePrefix(), reqId, q, opt, true);
    this.store.triggerHapticPreset('selection');
  }

  private resolveActivePermission(decision: string): void {
    if (this.isWithinCardSwitchCooldown()) {
      return;
    }
    const card: QueuedDecisionCard | null = this.activeCard;
    if (card === null || card.kind !== 'permission' || card.item.requestId.length === 0) {
      return;
    }
    const rev: number = this.store.resolvingPermissionKeysRevision;
    if (
      rev >= 0 &&
      this.store.isPermissionResolving(
        this.effectiveHostId,
        this.effectiveAgentId,
        card.item.requestId
      )
    ) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.resolvePermission(
      card.item.requestId,
      decision,
      this.scopedSession !== null ? this.effectiveHostId : undefined,
      this.scopedSession !== null ? this.effectiveAgentId : undefined
    );
  }

  private submitActiveQuestionForm(): void {
    if (this.isWithinCardSwitchCooldown()) {
      return;
    }
    const card: QueuedDecisionCard | null = this.activeCard;
    if (card === null || card.kind !== 'question') {
      return;
    }
    this.submitQuestionForm(card.item);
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
    return item.title.length > 0 ? item.title : '';
  }

  private submitQuestionForm(req: OrbitTimelineItemModel): void {
    if (this.isWithinCardSwitchCooldown() || this.isActiveQuestionSubmitting) {
      return;
    }
    const matrix = this.store.questionDrafts.buildFormAnswers(
      this.currentScopePrefix(),
      req.requestId,
      req.questions
    );
    if (matrix === null) {
      return;
    }
    this.clearAllCustomInputFocus();
    dismissHarmonyKeyboard(this.getUIContext());
    void this.submitQuestionAnswer(req.requestId, matrix);
  }

  @Builder
  private renderQueueStepper() {
    if (this.sortedDecisionQueue.length > 1) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        Row() {
          Text($r('app.string.decision_queue_counter', this.activeIndex + 1, this.sortedDecisionQueue.length))
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
            .fontFeature('"tnum" 1')
        }
        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
        .padding({
          left: OrbitTokens.SPACE_SM,
          right: OrbitTokens.SPACE_SM,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.chevron_backward'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.iconPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .accessibilityText($r('app.string.a11y_prev_decision'))
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            const total: number = this.sortedDecisionQueue.length;
            if (total <= 1) {
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            this.applyResolvedActiveCard((this.activeIndex - 1 + total) % total);
            this.store.triggerHapticPreset('selection');
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.chevron_forward'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.iconPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .accessibilityText($r('app.string.a11y_next_decision'))
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            const total: number = this.sortedDecisionQueue.length;
            if (total <= 1) {
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            this.applyResolvedActiveCard((this.activeIndex + 1) % total);
            this.store.triggerHapticPreset('selection');
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
      .alignItems(VerticalAlign.Center)
    }
  }

  private permissionHeaderSymbol(perm: OrbitTimelineItemModel): Resource {
    const key = `${perm.kind} ${perm.title}`.toLowerCase();
    if (key.includes('bash') || key.includes('shell') || key.includes('command') || key.includes('exec')) {
      return $r('sys.symbol.code_square');
    }
    if (key.includes('edit') || key.includes('write') || key.includes('patch') || key.includes('file')) {
      return $r('sys.symbol.doc_plaintext_and_pencil');
    }
    if (key.includes('read') || key.includes('view')) {
      return $r('sys.symbol.doc_plaintext');
    }
    if (key.includes('search') || key.includes('grep') || key.includes('glob')) {
      return $r('sys.symbol.magnifyingglass');
    }
    if (key.includes('agent') || key.includes('subagent')) {
      return $r('sys.symbol.AI_person');
    }
    return $r('sys.symbol.security_shield');
  }

  @Builder
  private renderPermissionDiffPreview(perm: OrbitTimelineItemModel, diff: PermissionDiffPreviewData) {
    Column({ space: OrbitTokens.SPACE_XS }) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        SymbolGlyph($r('sys.symbol.doc_text_on_doc_text'))
          .fontSize(13)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.iconSecondary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)

        Text(
          diff.filePath.length > 0
            ? stripWorkspacePrefix(diff.filePath, this.effectiveCwd)
            : $r('app.string.decision_proposed_diff')
        )
          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        Button('Git', { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(GIT_PILL_BTN_MOD)
          .constraintSize({
            minWidth: OrbitTokens.HIT_COMPACT,
            minHeight: OrbitTokens.CONTROL_PILL_SM
          })
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .labelStyle({
            maxLines: 1,
            overflow: TextOverflow.Ellipsis,
            minFontSize: OrbitTokens.FONT_META
          })
          .responseRegion(GIT_PILL_HIT_REGION)
          .accessibilityText($r('app.string.approval_viewDiff'))
          .onClick((): void => {
            guardClickAgainstDrawerSwipe((): void => {
              this.store.triggerHapticPreset('selection');
              this.store.openGitInspector(
                diff.filePath,
                this.scopedSession !== null ? this.effectiveCwd : undefined,
                this.scopedSession !== null ? this.effectiveHostId : undefined
              );
            });
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Scroll(this.diffHScroller) {
          Column({ space: OrbitTokens.SPACE_MICRO }) {
            ForEach(
              this.visiblePermissionDiffLines,
              (ln: PermissionDiffPreviewLine) => {
                Text(ln.text)
                  .attributeModifier(
                    ln.kind === 'added'
                      ? DIFF_ADDED_TEXT_MOD
                      : ln.kind === 'removed'
                        ? DIFF_REMOVED_TEXT_MOD
                        : ln.kind === 'hunk'
                          ? DIFF_HUNK_TEXT_MOD
                          : DIFF_CONTEXT_TEXT_MOD
                  )
                  .constraintSize({ minWidth: '100%' })
                  .copyOption(CopyOptions.LocalDevice)
                  .backgroundColor(
                    ln.kind === 'added'
                      ? ORBIT_COLOR.diffAddedBg
                      : ln.kind === 'removed'
                        ? ORBIT_COLOR.diffRemovedBg
                        : Color.Transparent
                  )
                  .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })
                  .maxLines(1)
              },
              (ln: PermissionDiffPreviewLine): string => ln.key
            )
          }
          .constraintSize({ minWidth: '100%' })
          .alignItems(HorizontalAlign.Start)
        }
        .align(Alignment.TopStart)
        .width('100%')
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .onTouch((event: TouchEvent): void => {
          handleOrbitHorizontalScrollTouch(event, this.diffHScroller);
        })
        .onWillScroll(
          (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
            return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.diffHScroller);
          }
        )
        .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
          handleOrbitHorizontalDidScroll(xOffset, scrollState);
        })
      }
      .align(Alignment.TopStart)
      .width('100%')
      .constraintSize({ maxHeight: this.resolvePermissionBodyMaxHeight(perm, true) })
      .scrollBar(BarState.Auto)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)

      if (diff.totalLines > COLLAPSED_DIFF_PREVIEW_LINES) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row() {
            Text(
              this.isDiffExpanded
                ? $r('app.string.common_showLess')
                : $r('app.string.git_show_all_lines', diff.totalLines)
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Start)
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_XS,
          right: OrbitTokens.SPACE_XS,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .borderRadius(OrbitTokens.RADIUS_XS)
        .attributeModifier(DIFF_TOGGLE_BTN_MOD)
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            const nextExpanded: boolean = !this.isDiffExpanded;
            OrbitTheme.animateDisclosure(
              this.getUIContext(),
              this.store.shellStore.reducedMotion,
              (): void => {
                this.isDiffExpanded = nextExpanded;
              }
            );
            if (!nextExpanded) {
              this.resetDiffHorizontalScroll();
            }
            this.store.triggerHapticPreset('selection');
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
    }
    .width('100%')
    .padding(OrbitTokens.SPACE_SM)
    .backgroundColor(ORBIT_COLOR.code)
    .borderRadius(OrbitTokens.RADIUS_SM)
    .alignItems(HorizontalAlign.Start)
    .clip(true)
  }

  @Builder
  private renderRecommendationBanner(perm: OrbitTimelineItemModel) {
    if (this.activeRouterRecommendation !== null) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        SymbolGlyph($r('sys.symbol.checkmark_shield'))
          .fontSize(14)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([
            this.activeRouterRecommendationIsDeny
              ? ORBIT_COLOR.statusDanger
              : ORBIT_COLOR.statusDirect
          ])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)

        Column({ space: 2 }) {
          Text(
            this.activeRouterRecommendationIsDeny
              ? $r('app.string.briefing_paRecommendDeny')
              : $r('app.string.briefing_paRecommendAllow')
          )
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
          if (this.activeRouterRecommendation.reason.trim().length > 0) {
            Text(this.activeRouterRecommendation.reason.trim())
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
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
        this.activeRouterRecommendationIsDeny
          ? ORBIT_COLOR.statusDangerSoft
          : ORBIT_COLOR.statusDirectSoft
      )
      .borderRadius(OrbitTokens.RADIUS_SM)
      .alignItems(VerticalAlign.Top)
    } else if (perm.guardianAssessment !== null) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        SymbolGlyph($r('sys.symbol.exclamationmark_shield_fill'))
          .fontSize(14)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([
            perm.guardianAssessment.risk_level === 'high'
              ? ORBIT_COLOR.statusDanger
              : perm.guardianAssessment.risk_level === 'medium'
                ? ORBIT_COLOR.statusWarning
                : ORBIT_COLOR.statusDirect
          ])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)

        Column({ space: OrbitTokens.SPACE_MICRO }) {
          Text(
            $r(
              'app.string.decision_guardian_banner',
              perm.guardianAssessment.risk_level,
              perm.guardianAssessment.decision
            )
          )
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
          if (perm.guardianAssessment.reason.trim().length > 0) {
            Text(perm.guardianAssessment.reason.trim())
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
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
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_SM)
      .alignItems(VerticalAlign.Top)
    }
  }

  @Builder
  private renderQuestionOptionsList(reqId: string, q: QuestionItemDto) {
    Column({ space: OrbitTokens.SPACE_XS }) {
      ForEach(
        q.options,
        (opt: string) => {
          DecisionQuestionOptionRow({
            optionLabel: opt,
            selectionKey: this.optionSelectionKey(reqId, q.id, opt),
            radioGroup: `${this.currentScopePrefix()}::${reqId}::${q.id}`,
            isMultiSelect: q.is_multi_select,
            isSelected: this.isOptionSelected(reqId, q.id, opt),
            isSubmitting: this.isActiveQuestionSubmitting,
            onSelectOption: (): void => {
              if (
                reqId.length === 0 ||
                this.isActiveQuestionSubmitting ||
                this.isWithinCardSwitchCooldown()
              ) {
                return;
              }
              this.selectOption(reqId, q, opt);
            }
          })
        },
        (opt: string): string => `${reqId}_${q.id}_${opt}`
      )
    }
    .width('100%')
  }

  @Builder
  private renderQuestionSubmitButton(label: ResourceStr) {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.isActiveQuestionSubmitting) {
          OrbitSpinner({ spinnerSize: 14, tone: 'onAccent' })
        }
        Text(label)
          .attributeModifier(
            orbitTextSubhead(
              this.canSubmitActiveQuestion || this.isActiveQuestionSubmitting
                ? ORBIT_COLOR.onAccent
                : ORBIT_COLOR.fgMuted,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.Center)
    }
    .attributeModifier(
      this.canSubmitActiveQuestion || this.isActiveQuestionSubmitting
        ? SUBMIT_ACTIVE_BTN_MOD
        : SUBMIT_INACTIVE_BTN_MOD
    )
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(OrbitTokens.RADIUS_SM)
    .opacity(this.isActiveQuestionSubmitting ? 0.65 : 1)
    .enabled(this.canSubmitActiveQuestion)
    .onClick((): void => {
      guardClickAgainstDrawerSwipe((): void => {
        this.submitActiveQuestionForm();
      });
    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
  }

  @Builder
  private renderPermissionCard(perm: OrbitTimelineItemModel) {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        SymbolGlyph(this.permissionHeaderSymbol(perm))
          .fontSize(15)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.statusWarning])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)

        Text(perm.title.length > 0 ? perm.title : $r('app.string.overview_subagentApprovalRequired'))
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        this.renderQueueStepper()
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      this.renderRecommendationBanner(perm)

      if (this.activePermissionDiff !== null) {
        this.renderPermissionDiffPreview(perm, this.activePermissionDiff)
      } else if (this.isActivePermissionPreviewExpandable) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          if (this.isPreviewExpanded) {
            Scroll() {
              Text(this.activePermissionPreview)
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
                .copyOption(CopyOptions.LocalDevice)
                .width('100%')
            }
            .align(Alignment.TopStart)
            .width('100%')
            .constraintSize({ maxHeight: this.resolvePermissionBodyMaxHeight(perm, false) })
            .scrollBar(BarState.Auto)
            .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          } else {
            Text(this.activePermissionPreview)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
              .copyOption(CopyOptions.LocalDevice)
              .width('100%')
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }

          Button({ type: ButtonType.Normal, stateEffect: true }) {
            Row() {
              Text(
                this.isPreviewExpanded
                  ? $r('app.string.decision_collapse_command')
                  : $r('app.string.decision_inspect_command')
              )
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            .justifyContent(FlexAlign.Start)
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_XS,
            right: OrbitTokens.SPACE_XS,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .borderRadius(OrbitTokens.RADIUS_XS)
          .attributeModifier(DIFF_TOGGLE_BTN_MOD)
          .accessibilityStateDescription(
            this.isPreviewExpanded
              ? $r('app.string.a11y_state_expanded')
              : $r('app.string.a11y_state_collapsed')
          )
          .onClick((): void => {
            guardClickAgainstDrawerSwipe((): void => {
              OrbitTheme.animateDisclosure(
                this.getUIContext(),
                this.store.shellStore.reducedMotion,
                (): void => {
                  this.isPreviewExpanded = !this.isPreviewExpanded;
                }
              );
              this.store.triggerHapticPreset('selection');
            });
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(OrbitTokens.SPACE_SM)
        .backgroundColor(ORBIT_COLOR.code)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .clip(true)
      } else {
        Column() {
          Text(
            this.activePermissionPreview.length > 0
              ? this.activePermissionPreview
              : $r('app.string.decision_permission_fallback_preview')
          )
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
            .copyOption(CopyOptions.LocalDevice)
            .width('100%')
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(OrbitTokens.SPACE_SM)
        .backgroundColor(ORBIT_COLOR.code)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .clip(true)
      }

      Column({ space: OrbitTokens.SPACE_SM }) {
        if (this.activePermissionActionLayout.primary !== null) {
          DecisionPermissionButton({
            label: this.activePermissionActionLayout.primary.label,
            buttonModifier: this.activePermissionActionLayout.primary.modifier,
            tone: this.activePermissionActionLayout.primary.tone,
            isDisabled: this.isActivePermissionResolving,
            isLoading:
              this.isActivePermissionResolving &&
              this.activePermissionResolvingDecision ===
                this.activePermissionActionLayout.primary.decision,
            onChoose: (): void => {
              const primaryAct: OrbitDecisionActionItem | null =
                this.activePermissionActionLayout.primary;
              if (primaryAct !== null) {
                this.resolveActivePermission(primaryAct.decision);
              }
            }
          })
        }

        ForEach(
          this.activePermissionActionLayout.rows,
          (actionRow: OrbitDecisionActionItem[]) => {
            Row({ space: OrbitTokens.SPACE_SM }) {
              ForEach(
                actionRow,
                (act: OrbitDecisionActionItem) => {
                  Row() {
                    DecisionPermissionButton({
                      label: act.label,
                      buttonModifier: act.modifier,
                      tone: act.tone,
                      isDisabled: this.isActivePermissionResolving,
                      isLoading:
                        this.isActivePermissionResolving &&
                        this.activePermissionResolvingDecision === act.decision,
                      onChoose: (): void => {
                        this.resolveActivePermission(act.decision);
                      }
                    })
                  }
                  .layoutWeight(1)
                },
                (act: OrbitDecisionActionItem): string => act.key
              )
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          },
          (actionRow: OrbitDecisionActionItem[], rIdx: number): string =>
            actionRow.length > 0 ? `${actionRow[0].key}_r${rIdx}_${actionRow.length}` : `empty_${rIdx}`
        )
      }
      .width('100%')
    }
    .width('100%')
    .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
    .padding(OrbitTokens.SPACE_MD)
    .borderRadius(OrbitTokens.RADIUS_XL)
    .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
    .onTouch((_ev: TouchEvent): void => {})
    .onAreaChange((_oldArea: Area, newArea: Area): void => {
      this.updateCardWidthBucket(newArea);
    })
  }

  @Builder
  private renderQuestionCard(qItem: OrbitTimelineItemModel) {
    Column({ space: OrbitTokens.SPACE_SM }) {
      // Pinned header bar
      Row({ space: OrbitTokens.SPACE_SM }) {
        SymbolGlyph($r('sys.symbol.questionmark_circle'))
          .fontSize(15)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.accentPrimary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)

        Text(
          (qItem.questions.length > 0 &&
            qItem.questions[0].header !== null &&
            qItem.questions[0].header.length > 0)
            ? qItem.questions[0].header
            : $r('app.string.decision_question_required')
        )
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        this.renderQueueStepper()
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Bounded scrollable question body keeping header & Submit CTA pinned (H19-01)
      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          ForEach(
            qItem.questions,
            (q: QuestionItemDto, qIdx: number) => {
              Column({ space: OrbitTokens.SPACE_SM }) {
                if (qIdx > 0 && q.header !== null && q.header.length > 0) {
                  Text(q.header.toUpperCase())
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Bold))
                }

                Text(q.question)
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .width('100%')

                if (q.options.length <= 6) {
                  this.renderQuestionOptionsList(qItem.requestId, q)
                } else {
                  Scroll() {
                    this.renderQuestionOptionsList(qItem.requestId, q)
                  }
                  .align(Alignment.TopStart)
                  .constraintSize({
                    maxHeight: this.resolveQuestionOptionsMaxHeight(qItem.questions.length > 0)
                  })
                  .scrollBar(BarState.Auto)
                  .nestedScroll(DECISION_OPTIONS_NESTED_SCROLL)
                  .width('100%')
                }

                CustomAnswerInputRow({
                  draft: this.getOrCreateCustomDraft(qItem.requestId, q.id),
                  showSendButton: false,
                  allowKeyboardSubmit: qItem.questions.length === 1 && !q.is_multi_select,
                  isSubmitting: this.isActiveQuestionSubmitting,
                  onDraftTextChange: (val: string): void => {
                    if (!q.is_multi_select && val.trim().length > 0) {
                      this.store.questionDrafts.clearOptionsForQuestion(
                        this.currentScopePrefix(),
                        qItem.requestId,
                        q.id
                      );
                    }
                  },
                  onFocusChange: (focused: boolean): void => {
                    this.handleCustomInputFocusChange(focused);
                  },
                  onSubmitSingle: (): void => {
                    this.submitActiveQuestionForm();
                  }
                })
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
            },
            (q: QuestionItemDto): string =>
              `${qItem.requestId.length > 0 ? qItem.requestId : qItem.seq}_${q.id}`
          )
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
      }
      .align(Alignment.TopStart)
      .width('100%')
      .constraintSize({
        maxHeight: this.resolveQuestionBodyMaxHeight(qItem.questions.length > 0)
      })
      .scrollBar(BarState.Auto)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)

      // Pinned Submit CTA at bottom (consistent select-then-submit for single & multi questions)
      if (qItem.questions.length === 1) {
        this.renderQuestionSubmitButton($r('app.string.decision_submit_selection'))
      } else if (qItem.questions.length > 1) {
        this.renderQuestionSubmitButton($r('app.string.decision_submit_answers'))
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
    .padding(OrbitTokens.SPACE_MD)
    .borderRadius(OrbitTokens.RADIUS_XL)
    .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
    .onTouch((_ev: TouchEvent): void => {})
    .onAreaChange((_oldArea: Area, newArea: Area): void => {
      this.updateCardWidthBucket(newArea);
    })
  }

  build() {
    if (this.activeCard !== null) {
      Column() {
        if (this.activeCard.kind === 'permission') {
          this.renderPermissionCard(this.activeCard.item)
        } else {
          this.renderQuestionCard(this.activeCard.item)
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .hitTestBehavior(HitTestMode.Transparent)
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: 0
      })
    }
  }
}
