import { PromptBadgeDto } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitTokens,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono
} from '../../theme/OrbitTokens';
import {
  SeparatedPromptBadges,
  separatePromptBadges,
  stripDuplicatedLeadingDirective
} from './StagePromptLogic';

export { SeparatedPromptBadges, separatePromptBadges, stripDuplicatedLeadingDirective };

/**
 * Shared prompt bubble used by both `StageTurnView` (user prompts) and
 * `StageAgentMessageCard` (`direct_prompt_bubble`), guaranteeing visual and
 * structural parity without duplicated badge/empty-bubble bugs.
 */
@ComponentV2
export struct StagePromptBubble {
  @Param displayText: string = '';
  @Param slashDirective: string = '';
  @Param badges: PromptBadgeDto[] = [];
  @Param inferredBadges: PromptBadgeDto[] = [];
  @Param sourceLabel: string = '';
  @Param canNavigateSource: boolean = false;
  @Param onTapSource: () => void = () => {};

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private promptExpanded: boolean = false;

  @Computed
  get isLongPrompt(): boolean {
    const body = this.trimmedBody;
    if (body.length > 220) {
      return true;
    }
    let newlines = 0;
    for (let i = 0; i < body.length; i++) {
      if (body.charCodeAt(i) === 10) {
        newlines += 1;
        if (newlines >= 4) {
          return true;
        }
      }
    }
    return false;
  }

  @Computed
  get separated(): SeparatedPromptBadges {
    const effectiveBadges = this.badges.length > 0 ? this.badges : this.inferredBadges;
    return separatePromptBadges(this.slashDirective, effectiveBadges);
  }

  @Computed
  get trimmedBody(): string {
    return stripDuplicatedLeadingDirective(this.displayText, this.separated.slashDirective);
  }

  @Computed
  get hasBubbleContent(): boolean {
    return this.separated.slashDirective.length > 0 || this.trimmedBody.length > 0;
  }

  @Computed
  get hasAnyVisibleContent(): boolean {
    return this.hasBubbleContent || this.separated.attachmentBadges.length > 0;
  }

  private badgeDisplaySymbol(kind: string): Resource {
    if (kind === 'image') {
      return $r('sys.symbol.picture');
    }
    if (kind === 'diff' || kind === 'staged' || kind === 'git_diff') {
      return $r('sys.symbol.arrow_left_arrow_right');
    }
    if (kind === 'terminal') {
      return $r('sys.symbol.code');
    }
    if (kind === 'quote') {
      return $r('sys.symbol.quote');
    }
    return $r('sys.symbol.doc_text');
  }

  build() {
    if (this.hasAnyVisibleContent) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        if (this.sourceLabel.trim().length > 0) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.person_2'))
              .fontSize(11)
              .fontColor([this.store.palette.fgMuted])
            Text(`From ${this.sourceLabel.trim()}`)
              .fontSize(OrbitTokens.FONT_META)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.store.palette.fgMuted)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            if (this.canNavigateSource) {
              this.onTapSource();
            }
          })
        }

        if (this.separated.attachmentBadges.length > 0) {
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.End }) {
            ForEach(
              this.separated.attachmentBadges,
              (badge: PromptBadgeDto, idx: number) => {
                Row({ space: 4 }) {
                  SymbolGlyph(this.badgeDisplaySymbol(badge.kind))
                    .fontSize(12)
                    .fontColor([this.store.palette.iconSecondary])
                  Text(badge.label)
                    .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
                    .maxLines(1)
                }
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .margin({ left: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                .backgroundColor(this.store.palette.recessed)
                .borderRadius(OrbitTokens.RADIUS_SM)
                .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                .alignItems(VerticalAlign.Center)
              },
              (badge: PromptBadgeDto, idx: number): string => `pb_${badge.kind}_${badge.label}_${idx}`
            )
          }
          .width('100%')
        }

        if (this.hasBubbleContent) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            if (this.separated.slashDirective.length > 0) {
              Text(this.separated.slashDirective)
                .attributeModifier(orbitTextMono(this.store.palette.accentPrimary, FontWeight.Medium))
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_MICRO,
                  bottom: OrbitTokens.SPACE_MICRO
                })
                .backgroundColor(this.store.palette.accentPrimarySoft)
                .borderRadius(999)
            }

            if (this.trimmedBody.length > 0) {
              Text(this.trimmedBody)
                .attributeModifier(orbitTextBody(this.store.palette.fgPrimary))
                .copyOption(CopyOptions.LocalDevice)
                .textAlign(TextAlign.Start)
                .maxLines(this.isLongPrompt && !this.promptExpanded ? 5 : 999)
                .textOverflow({ overflow: TextOverflow.Ellipsis })

              if (this.isLongPrompt) {
                Text(
                  this.promptExpanded
                    ? $r('app.string.stage_show_less')
                    : $r('app.string.stage_show_more')
                )
                  .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Medium))
                  .padding({ top: OrbitTokens.SPACE_MICRO })
              }
            }
          }
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .backgroundColor(this.store.palette.subtleSurface)
          .borderRadius(OrbitTokens.RADIUS_XL)
          .border({
            width: OrbitTokens.HAIRLINE,
            color: this.store.palette.hairline
          })
          .constraintSize({ maxWidth: '86%' })
          .alignItems(HorizontalAlign.Start)
          .onClick(() => {
            if (this.isLongPrompt) {
              this.promptExpanded = !this.promptExpanded;
              this.store.triggerHapticPreset('selection');
              return;
            }
            if (this.canNavigateSource) {
              this.onTapSource();
            }
          })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.End)
    }
  }
}
