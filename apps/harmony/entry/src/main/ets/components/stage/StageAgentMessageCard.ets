import { resolveScopedCwd } from '../../model/OrbitTypes';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextBody,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';
import { RichMarkdownView } from './RichMarkdownView';
import { resolveAgentVisibility } from './StageFoldLogic';

@ComponentV2
export struct StageAgentMessageCard {
  @Param @Require item: OrbitTimelineItemModel;
  @Param turnIndex: number = 0;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private get effectiveHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId;
  }

  private get effectiveAgentId(): string {
    return this.agentId.trim().length > 0 ? this.agentId.trim() : this.store.selectedAgentId;
  }

  private get effectiveCwd(): string {
    return resolveScopedCwd(this.effectiveHostId, this.cwd, this.store.selectedHostId, this.store.activeCwd);
  }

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
      : this.effectiveHostId;
    this.store.selectAgentOnHost(targetHost, targetAgent);
  }

  build() {
    if (this.resolvedVisibility === 'hidden') {
      // Hidden system/ack agent message renders nothing
    } else {
      // Both incoming delegated direct messages and inline agent cards render as left-aligned
      // hairline recessed surfaces (never impersonating human right-aligned StagePromptBubble).
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          OrbitIcon({
            icon: this.item.deliveryStatus === 'failed'
              ? $r('app.media.ic_lucide_triangle_alert')
              : $r('app.media.ic_lucide_message_square_text'),
            iconSize: 12,
            iconColor: this.item.deliveryStatus === 'failed'
              ? ORBIT_COLOR.statusDanger
              : ORBIT_COLOR.accentPrimary
          })
          Text(this.sourceLabel)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.item.deliveryStatus.length > 0) {
            Text(this.item.deliveryStatus)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          }
          if (this.canNavigateToSource()) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_arrow_up_right'),
              iconSize: 11,
              iconColor: ORBIT_COLOR.fgMuted
            })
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
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            .wordBreak(WordBreak.BREAK_WORD)
            .copyOption(CopyOptions.LocalDevice)
            .width('100%')
        } else if (this.item.blocks.length > 0 || this.displayBodyText.length > 0) {
          RichMarkdownView({
            modelBlocks: this.item.blocks,
            fallbackText: this.displayBodyText,
            turnIndex: this.turnIndex,
            hostId: this.effectiveHostId,
            cwd: this.effectiveCwd
          })
        }
      }
      .width('100%')
      .padding(OrbitTokens.SPACE_MD)
      .backgroundColor(ORBIT_COLOR.recessed)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({
        width: OrbitTokens.HAIRLINE,
        color: ORBIT_COLOR.hairline
      })
      .alignItems(HorizontalAlign.Start)
    }
  }
}
