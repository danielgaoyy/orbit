import { PendingPlanApprovalDto, nonBlankPath, resolveScopedCwd, stripWorkspacePrefix } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitButtonModifier,
  OrbitInputModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputSubhead,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitSpinner, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';
import { RichMarkdownView } from './RichMarkdownView';

const PLAN_NARROW_ACTION_THRESHOLD_VP: number = 460;

const PLAN_TOGGLE_BTN_MOD: OrbitButtonModifier = orbitButtonMeta(
  ORBIT_COLOR.fgSecondary,
  ORBIT_COLOR.subtleSurface
);
const PLAN_APPROVE_BTN_MOD: OrbitButtonModifier = orbitButtonSubhead(
  ORBIT_COLOR.onAccent,
  ORBIT_COLOR.accentPrimaryFill
);
const PLAN_REQUEST_CHANGES_BTN_MOD: OrbitButtonModifier = orbitButtonMeta(
  ORBIT_COLOR.fgPrimary,
  ORBIT_COLOR.subtleSurface
);
const PLAN_DISMISS_BTN_MOD: OrbitButtonModifier = orbitButtonMeta(
  ORBIT_COLOR.fgMuted,
  Color.Transparent
);
const PLAN_FEEDBACK_INPUT_MOD: OrbitInputModifier = orbitInputSubhead(
  ORBIT_COLOR.fgPrimary,
  ORBIT_COLOR.fgMuted,
  ORBIT_COLOR.recessed
);
const PLAN_TOGGLE_HIT_REGION: Rectangle = {
  x: 0,
  y: -4,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

@ComponentV2
export struct PlanReviewCard {
  @Param scopedSession: OrbitStageSession | null = null;
  @Param scopedHostId: string = '';
  @Param scopedAgentId: string = '';
  @Param scopedCwd: string = '';

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private isEditingPlan: boolean = false;
  @Local private editedMarkdown: string = '';
  @Local private feedbackText: string = '';
  @Local private isResolving: boolean = false;
  @Local private resolvingAction: string = '';
  @Local private activeRequestId: string = '';
  @Local private isNarrowCardWidth: boolean = false;

  private isEditorFocused: boolean = false;
  private isFeedbackFocused: boolean = false;

  @Computed
  get effectivePendingPlan(): PendingPlanApprovalDto | null {
    if (this.scopedSession !== null) {
      return this.scopedSession.pendingPlanApproval;
    }
    return this.store.stagePendingPlanApproval;
  }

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
    return resolveScopedCwd(this.effectiveHostId, this.scopedCwd, this.store.selectedHostId, this.store.activeCwd);
  }

  @Computed
  get effectivePendingPlanKey(): string {
    const pending = this.effectivePendingPlan;
    if (pending === null) {
      return '';
    }
    return `${pending.request_id}:${pending.plan_markdown.length}`;
  }

  private clearEditorFocusGuard(): void {
    if (this.isEditorFocused) {
      this.isEditorFocused = false;
      if (!this.isFeedbackFocused) {
        this.store.shellStore.setTextInputFocused(false);
      }
    }
  }

  private clearAllFocusGuards(): void {
    if (this.isEditorFocused || this.isFeedbackFocused) {
      this.isEditorFocused = false;
      this.isFeedbackFocused = false;
      this.store.shellStore.setTextInputFocused(false);
    }
  }

  @Monitor('effectivePendingPlanKey')
  onPlanChanged(_mon: IMonitor): void {
    const pending = this.effectivePendingPlan;
    if (pending === null) {
      this.clearAllFocusGuards();
      this.activeRequestId = '';
      this.isEditingPlan = false;
      this.editedMarkdown = '';
      this.feedbackText = '';
      this.isResolving = false;
      this.resolvingAction = '';
      return;
    }
    if (pending.request_id !== this.activeRequestId) {
      this.clearEditorFocusGuard();
      this.activeRequestId = pending.request_id;
      this.editedMarkdown = pending.plan_markdown;
      this.feedbackText = '';
      this.isEditingPlan = false;
      this.isResolving = false;
      this.resolvingAction = '';
    }
  }

  aboutToAppear(): void {
    this.isNarrowCardWidth =
      this.store.shellStore.breakpoint === 'sm' ||
      (this.scopedSession !== null &&
        this.store.shellStore.sidePanelWidthVp < PLAN_NARROW_ACTION_THRESHOLD_VP) ||
      this.store.shellStore.windowWidthVp < PLAN_NARROW_ACTION_THRESHOLD_VP;
    const pending = this.effectivePendingPlan;
    if (pending !== null) {
      this.activeRequestId = pending.request_id;
      this.editedMarkdown = pending.plan_markdown;
    }
  }

  aboutToDisappear(): void {
    this.clearAllFocusGuards();
  }

  private async submitResolution(
    pending: PendingPlanApprovalDto,
    action: string,
    targetMode: string | null
  ): Promise<void> {
    if (this.isResolving) {
      return;
    }
    this.clearAllFocusGuards();
    dismissHarmonyKeyboard(this.getUIContext());
    this.isResolving = true;
    this.resolvingAction = action;
    const editedArg: string | null =
      this.editedMarkdown.trim() !== pending.plan_markdown.trim()
        ? this.editedMarkdown
        : null;
    const feedbackArg: string | null =
      this.feedbackText.trim().length > 0 ? this.feedbackText.trim() : null;
    try {
      await this.store.resolvePlanApproval(
        pending.request_id,
        action,
        editedArg,
        feedbackArg,
        targetMode,
        this.scopedSession !== null ? this.effectiveHostId : undefined,
        this.scopedSession !== null ? this.effectiveAgentId : undefined
      );
    } finally {
      this.isResolving = false;
      this.resolvingAction = '';
    }
  }

  private submitActiveResolution(action: string, targetMode: string | null): void {
    const active: PendingPlanApprovalDto | null = this.effectivePendingPlan;
    if (active === null) {
      return;
    }
    void this.submitResolution(active, action, targetMode);
  }

  @Builder
  private renderApproveButton() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.isResolving && this.resolvingAction === 'approve_and_build') {
          OrbitSpinner({ spinnerSize: 14, tone: 'onAccent' })
        }
        Text($r('app.string.plan_approve_build'))
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.onAccent, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .minFontSize(OrbitTokens.FONT_META)
      }
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.Center)
    }
    .attributeModifier(PLAN_APPROVE_BTN_MOD)
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .opacity(this.isResolving ? 0.65 : 1)
    .enabled(!this.isResolving)
    .onClick((): void => {
      this.submitActiveResolution('approve_and_build', null);
    })
  }

  @Builder
  private renderRequestChangesButton(fillContainer: boolean) {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        if (this.isResolving && this.resolvingAction === 'request_changes') {
          OrbitSpinner({ spinnerSize: 14, tone: 'primary' })
        }
        Text($r('app.string.plan_request_changes'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.Center)
    }
    .attributeModifier(PLAN_REQUEST_CHANGES_BTN_MOD)
    .layoutWeight(fillContainer ? 1 : 0)
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .opacity(this.isResolving ? 0.65 : 1)
    .enabled(!this.isResolving)
    .onClick((): void => {
      this.submitActiveResolution('request_changes', 'plan');
    })
  }

  @Builder
  private renderDismissButton() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        if (this.isResolving && this.resolvingAction === 'dismiss') {
          OrbitSpinner({ spinnerSize: 14, tone: 'muted' })
        }
        Text($r('app.string.plan_dismiss'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.Center)
    }
    .attributeModifier(PLAN_DISMISS_BTN_MOD)
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .opacity(this.isResolving ? 0.65 : 1)
    .enabled(!this.isResolving)
    .onClick((): void => {
      this.submitActiveResolution('dismiss', 'plan');
    })
  }

  @Builder
  private renderCard(pending: PendingPlanApprovalDto) {
    Column({ space: OrbitTokens.SPACE_SM }) {
      // Header bar: title + Preview/Edit toggle
      Row({ space: OrbitTokens.SPACE_SM }) {
        SymbolGlyph($r('sys.symbol.doc_plaintext'))
          .fontSize(15)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.accentPrimary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)

        Column({ space: 2 }) {
          Text(
            pending.plan_title !== undefined && pending.plan_title !== null && pending.plan_title.trim().length > 0
              ? pending.plan_title.trim()
              : (pending.title.trim().length > 0 ? pending.title.trim() : $r('app.string.plan_review_title'))
          )
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          if (
            pending.plan_file_path !== undefined &&
            pending.plan_file_path !== null &&
            pending.plan_file_path.trim().length > 0
          ) {
            Text(stripWorkspacePrefix(pending.plan_file_path, this.effectiveCwd))
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button(
          this.isEditingPlan ? $r('app.string.plan_preview_markdown') : $r('app.string.plan_edit_markdown'),
          { type: ButtonType.Capsule, stateEffect: true }
        )
          .attributeModifier(PLAN_TOGGLE_BTN_MOD)
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis, minFontSize: OrbitTokens.FONT_META })
          .responseRegion(PLAN_TOGGLE_HIT_REGION)
          .accessibilitySelected(this.isEditingPlan)
          .onClick((): void => {
            this.store.triggerHapticPreset('selection');
            if (this.isEditingPlan) {
              this.clearEditorFocusGuard();
              dismissHarmonyKeyboard(this.getUIContext());
            }
            OrbitTheme.animateDisclosure(
              this.getUIContext(),
              this.store.shellStore.reducedMotion,
              (): void => {
                if (!this.isEditingPlan && this.editedMarkdown.length === 0) {
                  this.editedMarkdown = pending.plan_markdown;
                }
                this.isEditingPlan = !this.isEditingPlan;
              }
            );
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (pending.summary !== undefined && pending.summary !== null && pending.summary.trim().length > 0) {
        Text(pending.summary.trim())
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
          .width('100%')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      // Plan content viewport (Markdown Preview or Editable TextArea)
      if (this.isEditingPlan) {
        TextArea({ text: this.editedMarkdown })
          .fontSize(OrbitTokens.FONT_SUBHEAD)
          .fontFamily(OrbitTokens.FAMILY_MONO)
          .fontColor(ORBIT_COLOR.fgPrimary)
          .backgroundColor(ORBIT_COLOR.recessed)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .padding(OrbitTokens.SPACE_SM)
          .width('100%')
          .constraintSize({
            minHeight: this.store.keyboardHeightVp > 0 ? 96 : 140,
            maxHeight: this.store.keyboardHeightVp > 0 ? 140 : 260
          })
          .accessibilityText($r('app.string.plan_edit_markdown'))
          .onFocus((): void => {
            this.isEditorFocused = true;
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur((): void => {
            this.clearEditorFocusGuard();
          })
          .onChange((val: string): void => {
            this.editedMarkdown = val;
          })
          .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
      } else {
        Scroll() {
          Column() {
            RichMarkdownView({
              blocks: pending.blocks ?? [],
              fallbackText: this.editedMarkdown.length > 0 ? this.editedMarkdown : pending.plan_markdown,
              hostId: this.effectiveHostId,
              cwd: this.effectiveCwd
            })
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_SM)
          .alignItems(HorizontalAlign.Start)
        }
        .align(Alignment.TopStart)
        .width('100%')
        .constraintSize({ maxHeight: this.store.keyboardHeightVp > 0 ? 120 : 220 })
        .backgroundColor(ORBIT_COLOR.recessed)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .clip(true)
        .scrollBar(BarState.Auto)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
      }

      // Optional revision feedback
      TextInput({
        placeholder: $r('app.string.plan_feedback_placeholder'),
        text: this.feedbackText
      })
        .attributeModifier(PLAN_FEEDBACK_INPUT_MOD)
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .padding({
          left: OrbitTokens.SPACE_SM,
          right: OrbitTokens.SPACE_SM,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .width('100%')
        .onFocus((): void => {
          this.isFeedbackFocused = true;
          this.store.shellStore.setTextInputFocused(true);
        })
        .onBlur((): void => {
          this.isFeedbackFocused = false;
          if (!this.isEditorFocused) {
            this.store.shellStore.setTextInputFocused(false);
          }
        })
        .onChange((val: string): void => {
          this.feedbackText = val;
        })

      // Action buttons: Approve & Build | Request Changes | Dismiss
      if (this.isNarrowCardWidth) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          this.renderApproveButton()

          Row({ space: OrbitTokens.SPACE_SM }) {
            this.renderRequestChangesButton(true)
            this.renderDismissButton()
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
      } else {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Row() {
            this.renderApproveButton()
          }
          .layoutWeight(1)

          this.renderRequestChangesButton(false)
          this.renderDismissButton()
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
    .padding(OrbitTokens.SPACE_MD)
    .borderRadius(OrbitTokens.RADIUS_XL)
    .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
    .onAreaChange((_oldArea: Area, newArea: Area): void => {
      const measuredW: number = typeof newArea.width === 'number' ? newArea.width : 0;
      if (measuredW > 0) {
        const narrow: boolean = measuredW < PLAN_NARROW_ACTION_THRESHOLD_VP;
        if (narrow !== this.isNarrowCardWidth) {
          this.isNarrowCardWidth = narrow;
        }
      }
    })
  }

  build() {
    if (this.effectivePendingPlan !== null) {
      Column() {
        this.renderCard(this.effectivePendingPlan)
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_XS
      })
      .alignItems(HorizontalAlign.Center)
    }
  }
}
