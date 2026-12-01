import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitTokens,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { RichMarkdownView } from './RichMarkdownView';
import { resolveAgentVisibility } from './StageFoldLogic';
import { StagePromptBubble } from './StagePromptBubble';

@ComponentV2
export struct StageAgentMessageCard {
  @Param item: OrbitTimelineItemModel = new OrbitTimelineItemModel({ item_type: 'agent_message', seq: 0 });
  @Param turnIndex: number = 0;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  @Computed
  get resolvedVisibility(): 'hidden' | 'direct_prompt_bubble' | 'inline_card' {
    return resolveAgentVisibility(this.item.agentVisibility);
  }

  @Computed
  get resolvedSourceAgentId(): string {
    if (this.item.displaySourceAgentId.trim().length > 0) {
      return this.item.displaySourceAgentId.trim();
    }
    return this.item.sourceAgentId.trim();
  }

  @Computed
  get resolvedSourceHostId(): string {
    if (this.item.displaySourceHostId.trim().length > 0) {
      return this.item.displaySourceHostId.trim();
    }
    return this.item.sourceHostId.trim();
  }

  @Computed
  get sourceLabel(): string {
    if (this.item.displaySourceTitle.trim().length > 0) {
      return this.item.displaySourceTitle.trim();
    }
    if (this.item.sourceTitle.trim().length > 0) {
      return this.item.sourceTitle.trim();
    }
    if (this.resolvedSourceAgentId.length > 0) {
      return this.resolvedSourceAgentId;
    }
    return 'Agent';
  }

  @Computed
  get displayBodyText(): string {
    if (this.item.cleanText.trim().length > 0) {
      return this.item.cleanText.trim();
    }
    return this.item.rawText.trim();
  }

  @Computed
  get hasCleanedWrapperDiff(): boolean {
    const clean = this.item.cleanText.trim();
    const raw = this.item.rawText.trim();
    return clean.length > 0 && clean !== raw;
  }

  private canNavigateToSource(): boolean {
    return this.resolvedSourceAgentId.length > 0;
  }

  private navigateToSourceAgent(): void {
    const targetAgent = this.resolvedSourceAgentId;
    if (targetAgent.length === 0) {
      return;
    }
    const targetHost = this.resolvedSourceHostId.length > 0
      ? this.resolvedSourceHostId
      : this.store.selectedHostId;
    this.store.selectAgentOnHost(targetHost, targetAgent);
  }

  build() {
    if (this.resolvedVisibility === 'hidden') {
      // Hidden system/ack agent message renders nothing
    } else if (this.resolvedVisibility === 'direct_prompt_bubble') {
      // Direct prompt bubble shares StagePromptBubble with UserPrompt for 100% visual parity
      StagePromptBubble({
        displayText: this.displayBodyText,
        sourceLabel: this.sourceLabel,
        canNavigateSource: this.canNavigateToSource(),
        onTapSource: () => {
          this.navigateToSourceAgent();
        }
      })
    } else {
      // Inline agent message card: prefer cleaned text whenever protocol wrapper was stripped
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          SymbolGlyph($r('sys.symbol.person_2'))
            .fontSize(12)
            .fontColor([this.store.palette.accentPrimary])
          Text(this.sourceLabel)
            .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.item.deliveryStatus.length > 0) {
            Text(this.item.deliveryStatus)
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          }
          if (this.canNavigateToSource()) {
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(11)
              .fontColor([this.store.palette.fgMuted])
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          if (this.canNavigateToSource()) {
            this.navigateToSourceAgent();
          }
        })

        if (this.hasCleanedWrapperDiff || (this.item.cleanText.trim().length > 0 && this.item.blocks.length === 0)) {
          Text(this.displayBodyText)
            .attributeModifier(orbitTextSubhead(this.store.palette.fgSecondary))
            .copyOption(CopyOptions.LocalDevice)
            .width('100%')
        } else if (this.item.blocks.length > 0 || this.displayBodyText.length > 0) {
          RichMarkdownView({
            modelBlocks: this.item.blocks,
            fallbackText: this.displayBodyText,
            turnIndex: this.turnIndex
          })
        }
      }
      .width('100%')
      .padding(OrbitTokens.SPACE_MD)
      .backgroundColor(this.store.palette.recessed)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({
        width: OrbitTokens.HAIRLINE,
        color: this.store.palette.hairline
      })
      .alignItems(HorizontalAlign.Start)
    }
  }
}
