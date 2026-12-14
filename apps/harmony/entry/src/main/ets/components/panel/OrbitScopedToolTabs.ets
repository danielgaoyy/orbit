import { LengthMetrics } from '@kit.ArkUI';
import {
  SideQuestionStepDto,
  basenameOfPath,
  formatProviderLabel
} from '../../model/OrbitTypes';
import {
  OrbitHarmonyStore,
  OrbitScopedSideQuestionState,
  OrbitSideQuestionEntryItem
} from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitSidePanelTab } from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitInputSubhead,
  orbitTextBody,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';

export {
  OrbitScopedFileViewerTabView,
  OrbitScopedFilesTabView,
  OrbitScopedGitTabView
} from './OrbitScopedGitAndFilesTabs';
export {
  OrbitScopedBoardTabView,
  OrbitScopedTerminalTabView
} from './OrbitScopedTerminalAndBoardTabs';
export { WorktreeHandoffSheet } from '../sheets/WorktreeHandoffSheet';
export { WorkspaceScriptsSheet } from '../sheets/WorkspaceScriptsSheet';
export { CreateWorkspaceV2Sheet } from '../sheets/CreateWorkspaceV2Sheet';
export { RenameWorkspaceSheet } from '../sheets/RenameWorkspaceSheet';

/**
 * Unified Scoped Side Question (`/btw`) tab (`kind === 'side_question'`).
 * - P1-1 + P1-2: Reads and writes the per-scope side-question state hosted in `OrbitHarmonyStore`
 *   (shared cleanly with Composer `/btw` submissions), isolating drafts/prompts/answers/streaming
 *   across sessions and preserving live answers across tab/scope switches without leaking or getting stuck.
 */
@ComponentV2
export struct OrbitScopedSideQuestionTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.syncSideThreadForScope();
  }

  aboutToDisappear(): void {
    this.store.shellStore.setTextInputFocused(false);
  }

  @Monitor('tab', 'scopeKey')
  onScopeChanged(): void {
    this.syncSideThreadForScope();
  }

  private syncSideThreadForScope(): void {
    this.store.hydrateAndWarmScopedSideQuestion(
      this.effectiveScopeKey,
      this.tab.hostId,
      this.tab.agentId,
      this.tab.cwd ?? ''
    );
  }

  @Computed
  get effectiveScopeKey(): string {
    if (this.scopeKey.trim().length > 0) {
      return this.scopeKey.trim();
    }
    return this.store.sidePanelStore.scopeKeyFor(this.tab.hostId, this.tab.agentId);
  }

  @Computed
  get resolvedSideModelLabel(): string {
    const rawModel = (this.sideState.model ?? '').trim();
    const provider = this.sideState.provider.trim();
    if (rawModel.length === 0) {
      return provider.length > 0 ? formatProviderLabel(provider) : '';
    }
    const models = this.store.modelsForHostProvider(this.tab.hostId, provider);
    for (let i = 0; i < models.length; i += 1) {
      if (models[i].id === rawModel && models[i].label.trim().length > 0) {
        return models[i].label.trim();
      }
    }
    const allCatalogs = this.store.providerCatalogsForHost(this.tab.hostId);
    for (let c = 0; c < allCatalogs.length; c += 1) {
      const catModels = allCatalogs[c].models;
      for (let m = 0; m < catModels.length; m += 1) {
        if (catModels[m].id === rawModel && catModels[m].label.trim().length > 0) {
          return catModels[m].label.trim();
        }
      }
    }
    return rawModel;
  }

  @Computed
  get sideState(): OrbitScopedSideQuestionState {
    const _rev = this.store.sideQuestionRevision;
    if (_rev < 0) {
      // Keep V2 reactive dependency on sideQuestionRevision
    }
    return this.store.getScopedSideQuestionState(
      this.effectiveScopeKey,
      this.tab.hostId,
      this.tab.agentId,
      this.tab.cwd ?? ''
    );
  }

  @Computed
  get canSubmitQuestion(): boolean {
    return this.sideState.draft.trim().length > 0 && this.tab.hostId.trim().length > 0;
  }

  @Computed
  get canPromoteHeaderAction(): boolean {
    return (
      this.sideState.entries.length > 0 &&
      this.store.hostSupportsRichSideSessions(this.tab.hostId)
    );
  }

  @Computed
  get canClearHeaderAction(): boolean {
    return (
      this.sideState.entries.length > 0 ||
      this.sideState.prompt.length > 0 ||
      this.sideState.answer.length > 0 ||
      this.sideState.error.length > 0
    );
  }

  @Computed
  get visibleHeaderActionCount(): number {
    let count: number = 0;
    if (this.sideState.streaming) {
      count += 1;
    }
    if (this.canPromoteHeaderAction) {
      count += 1;
    }
    if (this.canClearHeaderAction) {
      count += 1;
    }
    return count;
  }

  private stepStatusSymbol(status: string): Resource {
    if (status === 'blocked') {
      return $r('sys.symbol.exclamationmark_triangle');
    }
    if (status === 'failed') {
      return $r('sys.symbol.xmark_circle');
    }
    return $r('sys.symbol.smallcircle_filled_circle');
  }

  private stepStatusColor(status: string): ResourceColor {
    if (status === 'blocked') {
      return this.store.palette.statusWarning;
    }
    if (status === 'failed') {
      return this.store.palette.statusDanger;
    }
    return this.store.palette.fgMuted;
  }

  private submitQuestion(): void {
    const clean = this.sideState.draft.trim();
    if (clean.length === 0 || this.tab.hostId.trim().length === 0) {
      return;
    }
    this.store.triggerHapticPreset('selection');
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.submitScopedSideQuestion(
      this.effectiveScopeKey,
      this.tab.hostId,
      this.tab.agentId,
      this.tab.cwd ?? '',
      clean,
      'user'
    );
  }

  @Builder
  private renderHeaderActions(): void {
    if (this.sideState.streaming) {
      Button($r('app.string.action_stop'), { type: ButtonType.Capsule, stateEffect: true })
        .attributeModifier(
          orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft)
        )
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .onClick((): void => {
          this.store.cancelScopedSideQuestion(this.effectiveScopeKey);
          this.store.triggerHapticPreset('selection');
        })
    }

    if (this.canPromoteHeaderAction) {
      Button($r('app.string.sideQuestion_promoteAction'), { type: ButtonType.Capsule, stateEffect: true })
        .attributeModifier(
          orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
        )
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .onClick((): void => {
          this.store.promoteScopedSideQuestionToSession(this.effectiveScopeKey, false);
          this.store.triggerHapticPreset('selection');
        })
    }

    if (this.canClearHeaderAction) {
      Button($r('app.string.side_question_clear'), { type: ButtonType.Capsule, stateEffect: true })
        .attributeModifier(
          orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface)
        )
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .onClick((): void => {
          this.store.clearScopedSideQuestion(this.effectiveScopeKey);
          this.store.triggerHapticPreset('selection');
        })
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Column({ space: OrbitTokens.SPACE_MICRO }) {
            if (!this.compactSheetMode) {
              Text($r('app.string.side_question_title'))
                .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
            }
            Text(
              `${this.tab.cwd !== null && this.tab.cwd.length > 0 ? basenameOfPath(this.tab.cwd) : this.tab.hostId}` +
              `${this.resolvedSideModelLabel.length > 0 ? ` · ${this.resolvedSideModelLabel}` : ''}`
            )
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          if (this.visibleHeaderActionCount === 1) {
            this.renderHeaderActions()
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.visibleHeaderActionCount >= 2) {
          Flex({
            wrap: FlexWrap.Wrap,
            alignItems: ItemAlign.Center,
            space: {
              main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
              cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
            }
          }) {
            this.renderHeaderActions()
          }
          .width('100%')
        }
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(HorizontalAlign.Start)

      Scroll() {
        Column({ space: OrbitTokens.SPACE_SM }) {
          if (this.sideState.entries.length === 0 && !this.sideState.streaming) {
            Text($r('app.string.side_question_empty_hint'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .padding(OrbitTokens.SPACE_MD)
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .width('100%')
          } else if (this.sideState.entries.length === 0 && this.sideState.streaming) {
            Row({ space: OrbitTokens.SPACE_XS }) {
              OrbitSpinner({ spinnerSize: 12, tone: 'secondary' })
              Text($r('app.string.sideQuestion_thinkingLabel'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .alignItems(VerticalAlign.Center)
          } else {
            Repeat<OrbitSideQuestionEntryItem>(this.sideState.entries)
              .each((ri: RepeatItem<OrbitSideQuestionEntryItem>): void => {
                Column({ space: OrbitTokens.SPACE_XS }) {
                  Text(ri.item.question)
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                    .width('100%')
                    .padding(OrbitTokens.SPACE_MD)
                    .backgroundColor(this.store.palette.subtleSurface)
                    .borderRadius(OrbitTokens.RADIUS_MD)

                  if (ri.item.steps.length > 0) {
                    Column({ space: OrbitTokens.SPACE_MICRO }) {
                      Repeat<SideQuestionStepDto>(ri.item.steps)
                        .each((stepRi: RepeatItem<SideQuestionStepDto>): void => {
                          Row({ space: OrbitTokens.SPACE_XS }) {
                            Stack({ alignContent: Alignment.Center }) {
                              SymbolGlyph(this.stepStatusSymbol(stepRi.item.status))
                                .fontSize(12)
                                .minFontScale(1)
                                .maxFontScale(1)
                                .fontColor([this.stepStatusColor(stepRi.item.status)])
                                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                            }
                            .width(14)
                            .height(14)
                            .flexShrink(0)

                            Text(stepRi.item.label)
                              .attributeModifier(
                                orbitTextMeta(this.stepStatusColor(stepRi.item.status))
                              )
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .layoutWeight(1)
                          }
                          .width('100%')
                          .alignItems(VerticalAlign.Center)
                        })
                        .key((step: SideQuestionStepDto, stepIndex: number): string =>
                          step.step_id.length > 0 ? step.step_id : `step_${stepIndex}`
                        )
                    }
                    .width('100%')
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                  }

                  if (ri.item.error.length > 0) {
                    Text(ri.item.error)
                      .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                      .width('100%')
                      .padding(OrbitTokens.SPACE_SM)
                      .backgroundColor(this.store.palette.statusDangerSoft)
                      .borderRadius(OrbitTokens.RADIUS_MD)
                  }

                  if (ri.item.answer.length > 0 || ri.item.streaming) {
                    Column({ space: OrbitTokens.SPACE_XS }) {
                      if (ri.item.streaming && ri.item.answer.length === 0) {
                        Row({ space: OrbitTokens.SPACE_XS }) {
                          OrbitSpinner({ spinnerSize: 12, tone: 'secondary' })
                          Text($r('app.string.sideQuestion_thinkingLabel'))
                            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                        }
                      } else {
                        Text(ri.item.answer)
                          .attributeModifier(orbitTextBody(this.store.palette.fgPrimary))
                          .copyOption(CopyOptions.LocalDevice)
                          .width('100%')
                      }
                    }
                    .width('100%')
                    .padding(OrbitTokens.SPACE_MD)
                    .backgroundColor(this.store.palette.listCard)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                  }

                  if (ri.item.writeBlocks.length > 0) {
                    Column({ space: OrbitTokens.SPACE_SM }) {
                      Text(ri.item.writeBlocks.join(' · '))
                        .attributeModifier(orbitTextMeta(this.store.palette.statusWarning))
                        .width('100%')
                      Button($r('app.string.sideQuestion_promoteToEdit'), {
                        type: ButtonType.Capsule,
                        stateEffect: true
                      })
                        .attributeModifier(
                          orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.listCard)
                        )
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .padding({
                          left: OrbitTokens.SPACE_MD,
                          right: OrbitTokens.SPACE_MD,
                          top: OrbitTokens.SPACE_XS,
                          bottom: OrbitTokens.SPACE_XS
                        })
                        .onClick((): void => {
                          this.store.promoteScopedSideQuestionToSession(this.effectiveScopeKey, false);
                          this.store.triggerHapticPreset('selection');
                        })
                    }
                    .width('100%')
                    .padding(OrbitTokens.SPACE_SM)
                    .backgroundColor(this.store.palette.statusWarningSoft)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                    .alignItems(HorizontalAlign.Start)
                  }

                  if (ri.item.cancelled) {
                    Text($r('app.string.sideQuestion_stoppedLabel'))
                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                      .width('100%')
                  }
                }
                .width('100%')
              })
              .key((entry: OrbitSideQuestionEntryItem, index: number): string =>
                entry.id.length > 0 ? entry.id : `entry_${index}`
              )
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      .onWillScroll(
        (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (
            isUserInitiatedScrollSource(scrollSource) &&
            Math.abs(yOffset) > 1 &&
            this.store.keyboardHeightVp > 0
          ) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )

      Row({ space: OrbitTokens.SPACE_XS }) {
        TextInput({ placeholder: $r('app.string.side_question_input_placeholder'), text: this.sideState.draft })
          .attributeModifier(
            orbitInputSubhead(
              this.store.palette.fgPrimary,
              this.store.palette.fgMuted,
              this.store.palette.recessed
            )
          )
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .borderRadius(OrbitTokens.RADIUS_XL)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .layoutWeight(1)
          .onFocus(() => {
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur(() => {
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string) => {
            this.store.setScopedSideQuestionDraft(
              this.effectiveScopeKey,
              this.tab.hostId,
              this.tab.agentId,
              this.tab.cwd ?? '',
              val
            );
          })
          .enterKeyType(EnterKeyType.Send)
          .onSubmit(() => {
            this.submitQuestion();
          })

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.arrow_up'))
            .fontSize(OrbitTokens.MENU_SYMBOL_SIZE)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Medium)
            .fontColor([
              this.canSubmitQuestion
                ? this.store.palette.onAccent
                : this.store.palette.fgMuted
            ])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .enabled(this.canSubmitQuestion)
        .backgroundColor(
          this.canSubmitQuestion
            ? this.store.palette.accentPrimaryFill
            : this.store.palette.subtleSurface
        )
        .accessibilityText($r('app.string.action_send'))
        .onClick((): void => {
          this.submitQuestion();
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_SM
          : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
      })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}
