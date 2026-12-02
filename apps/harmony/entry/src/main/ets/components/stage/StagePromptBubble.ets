import { PromptBadgeDto } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';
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

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private promptExpanded: boolean = false;

  @Monitor('displayText')
  onPromptDisplayChanged(_mon: IMonitor): void {
    this.promptExpanded = false;
  }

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

  private badgeDisplaySymbol(kind: string, label: string): Resource {
    if (kind === 'image') {
      return $r('app.media.ic_lucide_file_image');
    }
    if (kind === 'staged') {
      return $r('app.media.ic_lucide_git_compare_arrows');
    }
    if (kind === 'diff' || kind === 'git_diff') {
      return $r('app.media.ic_lucide_file_diff');
    }
    if (kind === 'terminal') {
      return $r('app.media.ic_lucide_square_terminal');
    }
    if (kind === 'quote') {
      return $r('app.media.ic_lucide_quote');
    }
    return resolveSemanticFileSymbol(label.startsWith('@') ? label.substring(1) : label);
  }

  private sourceProvenanceIcon(): Resource {
    const lower = this.sourceLabel.trim().toLowerCase();
    if (lower.includes('personal') || lower.includes('个人代理') || lower.includes('router')) {
      return $r('app.media.ic_lucide_bot');
    }
    return $r('app.media.ic_lucide_message_square_text');
  }

  build() {
    if (this.hasAnyVisibleContent) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        if (this.sourceLabel.trim().length > 0) {
          Row({ space: 4 }) {
            OrbitIcon({
              icon: this.sourceProvenanceIcon(),
              iconSize: 11,
              iconColor: ORBIT_COLOR.fgMuted
            })
            Text(`From ${this.sourceLabel.trim()}`)
              .fontSize(OrbitTokens.FONT_META)
              .fontWeight(FontWeight.Medium)
              .fontColor(ORBIT_COLOR.fgMuted)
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
                  OrbitIcon({
                    icon: this.badgeDisplaySymbol(badge.kind, badge.label),
                    iconSize: 12,
                    iconColor: ORBIT_COLOR.iconSecondary
                  })
                  Text(badge.label)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                    .maxLines(1)
                }
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .margin({ left: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                .backgroundColor(ORBIT_COLOR.recessed)
                .borderRadius(OrbitTokens.RADIUS_SM)
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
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
                .attributeModifier(orbitTextMono(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_MICRO,
                  bottom: OrbitTokens.SPACE_MICRO
                })
                .backgroundColor(ORBIT_COLOR.accentPrimarySoft)
                .borderRadius(999)
            }

            if (this.trimmedBody.length > 0) {
              Text(this.trimmedBody)
                .attributeModifier(orbitTextBody(ORBIT_COLOR.fgPrimary))
                .lineHeight(OrbitTokens.LINE_HEIGHT_BUBBLE)
                .letterSpacing(0.1)
                .wordBreak(WordBreak.BREAK_WORD)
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
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                  .padding({ top: OrbitTokens.SPACE_MICRO })
              }
            }
          }
          .padding({
            left: 14,
            right: 14,
            top: 10,
            bottom: 10
          })
          .backgroundColor(ORBIT_COLOR.subtleSurface)
          .borderRadius(OrbitTokens.RADIUS_XL)
          .border({
            width: OrbitTokens.HAIRLINE,
            color: ORBIT_COLOR.hairline
          })
          .constraintSize({ maxWidth: '86%' })
          .alignItems(HorizontalAlign.Start)
          .clip(true)
          .onClick(() => {
            if (this.isLongPrompt) {
              OrbitTheme.animateDisclosure(
                this.getUIContext(),
                this.store.shellStore.reducedMotion,
                () => {
                  this.promptExpanded = !this.promptExpanded;
                }
              );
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
