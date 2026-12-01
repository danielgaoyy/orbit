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
              .fontSize(11)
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
                .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                .margin({ left: 4, bottom: 4 })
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
                .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                .backgroundColor(this.store.palette.accentPrimarySoft)
                .borderRadius(999)
            }

            if (this.trimmedBody.length > 0) {
              Text(this.trimmedBody)
                .attributeModifier(orbitTextBody(this.store.palette.fgPrimary))
                .copyOption(CopyOptions.LocalDevice)
                .textAlign(TextAlign.Start)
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
          .constraintSize({ maxWidth: '88%' })
          .alignItems(HorizontalAlign.Start)
          .onClick(() => {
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
