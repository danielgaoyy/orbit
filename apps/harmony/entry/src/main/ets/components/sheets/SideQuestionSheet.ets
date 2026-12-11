import { basenameOfPath } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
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
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';

@ComponentV2
export struct SideQuestionSheet {
  @Local questionDraft: string = '';

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToDisappear(): void {
    this.store.shellStore.setTextInputFocused(false);
  }

  private get hasActionPills(): boolean {
    return (
      this.store.sideQuestionStreaming ||
      this.store.sideQuestionPrompt.length > 0 ||
      this.store.sideQuestionAnswer.length > 0
    );
  }

  private submitQuestion(): void {
    const clean = this.questionDraft.trim();
    if (clean.length === 0) {
      return;
    }
    this.store.shellStore.setTextInputFocused(false);
    dismissHarmonyKeyboard(this.getUIContext());
    this.questionDraft = '';
    this.store.askSideQuestion(clean);
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: 'Side Question',
        subtitle: `/btw · Ephemeral Q&A in ${basenameOfPath(this.store.activeCwd)}`,
        onClose: (): void => {
          this.store.shellStore.setTextInputFocused(false);
          dismissHarmonyKeyboard(this.getUIContext());
          this.store.showSideQuestionSheet = false;
        }
      })

      Column({ space: OrbitTokens.SPACE_MD }) {
        if (this.hasActionPills) {
          Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
            if (this.store.sideQuestionStreaming) {
              Button($r('app.string.action_stop'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .margin({ right: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                .onClick((): void => {
                  this.store.cancelScopedSideQuestion(this.store.sidePanelStore.activeScopeKey);
                })
            }

            if (
              this.store.sideQuestionAnswer.length > 0 &&
              this.store.hostSupportsRichSideSessions(this.store.selectedHostId)
            ) {
              Button($r('app.string.sideQuestion_promoteAction'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .margin({ right: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                .onClick((): void => {
                  this.store.promoteScopedSideQuestionToSession(this.store.sidePanelStore.activeScopeKey, false);
                })
            }

            if (this.store.sideQuestionAnswer.length > 0) {
              Button('Copy', { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .margin({ right: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                .onClick((): void => {
                  this.store.copyToClipboard(this.store.sideQuestionAnswer, 'Copied answer');
                })
            }

            if (this.store.sideQuestionPrompt.length > 0 || this.store.sideQuestionAnswer.length > 0) {
              Button('Clear', { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .margin({ right: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                .onClick((): void => {
                  this.store.clearSideQuestion();
                })
            }
          }
          .width('100%')
        }

        Scroll() {
          Column({ space: OrbitTokens.SPACE_MD }) {
            if (this.store.sideQuestionPrompt.length === 0 && !this.store.sideQuestionStreaming) {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Text('Ask without disturbing the thread')
                  .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                Text('Uses a lightweight summary of the active conversation without modifying agent history or interrupting a running turn.')
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                  .textAlign(TextAlign.Center)
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_XL)
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .alignItems(HorizontalAlign.Center)
            } else {
              if (this.store.sideQuestionPrompt.length > 0) {
                Column({ space: 4 }) {
                  Text('Question')
                    .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                  Text(this.store.sideQuestionPrompt)
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                    .width('100%')
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_MD)
                .backgroundColor(this.store.palette.subtleSurface)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .alignItems(HorizontalAlign.Start)
              }

              if (this.store.sideQuestionError.length > 0) {
                Text(this.store.sideQuestionError)
                  .attributeModifier(orbitTextSubhead(this.store.palette.statusDanger))
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .backgroundColor(this.store.palette.statusDangerSoft)
                  .borderRadius(OrbitTokens.RADIUS_MD)
              }

              if (this.store.sideQuestionAnswer.length > 0 || this.store.sideQuestionStreaming) {
                Column({ space: OrbitTokens.SPACE_SM }) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Text('Answer')
                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                    if (this.store.sideQuestionStreaming) {
                      OrbitSpinner({
                        spinnerSize: 13,
                        tone: 'secondary'
                      })
                    }
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)

                  Text(
                    this.store.sideQuestionAnswer.length > 0
                      ? this.store.sideQuestionAnswer
                      : 'Thinking…'
                  )
                    .attributeModifier(orbitTextBody(this.store.palette.fgPrimary))
                    .copyOption(CopyOptions.LocalDevice)
                    .width('100%')
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .alignItems(HorizontalAlign.Start)
              }
            }
          }
          .width('100%')
        }
        .width('100%')
        .layoutWeight(1)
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
          TextInput({ placeholder: 'Ask a quick side question…', text: this.questionDraft })
            .attributeModifier(
              orbitInputSubhead(
                this.store.palette.fgPrimary,
                this.store.palette.fgMuted,
                this.store.palette.listCard
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .borderRadius(OrbitTokens.RADIUS_XL)
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
            .layoutWeight(1)
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string): void => {
              this.questionDraft = val;
            })
            .enterKeyType(EnterKeyType.Send)
            .onSubmit((): void => {
              this.submitQuestion();
            })

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.arrow_up'))
              .fontSize(18)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.questionDraft.trim().length > 0
                  ? this.store.palette.onAccent
                  : this.store.palette.fgMuted
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(OrbitTokens.HIT_MIN)
          .height(OrbitTokens.HIT_MIN)
          .padding(0)
          .backgroundColor(
            this.questionDraft.trim().length > 0
              ? this.store.palette.accentPrimaryFill
              : this.store.palette.subtleSurface
          )
          .accessibilityText('Ask side question')
          .onClick((): void => {
            this.submitQuestion();
          })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .layoutWeight(1)
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_MD,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_MD
          : Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.groupedCanvas)
  }
}
