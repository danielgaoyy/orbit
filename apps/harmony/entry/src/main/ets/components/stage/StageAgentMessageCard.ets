import { RichBlockDto, resolveScopedCwd } from '../../model/OrbitTypes';
import {
  OrbitRichBlockModel,
  OrbitTimelineItemModel,
  deriveRichBlockKey
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  OrbitInteractiveRowModifier,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';
import { RichMarkdownView } from './RichMarkdownView';
import { resolveAgentVisibility } from './StageFoldLogic';

const AGENT_HEADER_PRESS_BG_MOD: OrbitInteractiveRowModifier = orbitInteractiveRowBg(
  Color.Transparent,
  ORBIT_COLOR.headerBtnPressed,
  true
);

const AGENT_CARD_PAD_NAVIGABLE: Padding = {
  left: OrbitTokens.SPACE_XS,
  right: OrbitTokens.SPACE_XS,
  top: OrbitTokens.SPACE_XS,
  bottom: OrbitTokens.SPACE_MD
};

const AGENT_CARD_PAD_STATIC: Padding = {
  left: OrbitTokens.SPACE_MD,
  right: OrbitTokens.SPACE_MD,
  top: OrbitTokens.SPACE_MD,
  bottom: OrbitTokens.SPACE_MD
};

@ComponentV2
export struct StageAgentMessageCard {
  @Param @Require item: OrbitTimelineItemModel;
  @Param turnIndex: number = 0;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';

  @Local private parsedCleanBlocks: OrbitRichBlockModel[] = [];
  private lastParsedCleanText: string = '';
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  aboutToAppear(): void {
    this.syncParsedCleanBlocks();
  }

  aboutToReuse(): void {
    this.syncParsedCleanBlocks();
  }

  @Monitor('item', 'item.cleanText', 'item.rawText', 'item.blocks')
  onBodySourceChanged(_mon: IMonitor): void {
    this.syncParsedCleanBlocks();
  }

  private syncParsedCleanBlocks(): void {
    const needsCleanParse: boolean =
      this.hasCleanedWrapperDiff ||
      (this.item.blocks.length === 0 && this.displayBodyText.length > 0);
    if (!needsCleanParse || this.displayBodyText.length === 0) {
      if (this.lastParsedCleanText.length > 0 || this.parsedCleanBlocks.length > 0) {
        this.lastParsedCleanText = '';
        this.parsedCleanBlocks = [];
      }
      return;
    }
    const source: string = this.displayBodyText;
    if (source === this.lastParsedCleanText) {
      return;
    }
    this.lastParsedCleanText = source;
    const dtoBlocks: RichBlockDto[] = this.store.parseMarkdownBlocksForPreview(source);
    const models: OrbitRichBlockModel[] = [];
    for (let i = 0; i < dtoBlocks.length; i++) {
      models.push(new OrbitRichBlockModel(deriveRichBlockKey(dtoBlocks[i], i), dtoBlocks[i]));
    }
    this.parsedCleanBlocks = models;
  }

  private get effectiveHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId;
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
  get sourceLabelText(): string {
    if (this.item.displaySourceTitle.trim().length > 0) {
      return this.item.displaySourceTitle.trim();
    }
    if (this.item.sourceTitle.trim().length > 0) {
      return this.item.sourceTitle.trim();
    }
    if (this.resolvedSourceAgentId.length > 0) {
      return this.resolvedSourceAgentId;
    }
    return '';
  }

  @Computed
  get sourceLabel(): ResourceStr {
    return this.sourceLabelText.length > 0
      ? this.sourceLabelText
      : $r('app.string.briefing_agentFallback');
  }

  @Computed
  get isDeliveryFailure(): boolean {
    const status = this.item.deliveryStatus;
    return status === 'dropped' || status === 'failed';
  }

  @Computed
  get deliveryStatusLabel(): ResourceStr | null {
    const status = this.item.deliveryStatus;
    if (status.length === 0) {
      return null;
    }
    if (status === 'queued') {
      return $r('app.string.stage_delivery_queued');
    }
    if (status === 'dispatched') {
      return $r('app.string.stage_delivery_dispatched');
    }
    if (status === 'settled') {
      return $r('app.string.stage_delivery_settled');
    }
    if (status === 'dropped') {
      return $r('app.string.stage_delivery_dropped');
    }
    if (status === 'failed') {
      return $r('app.string.stage_delivery_failed');
    }
    return status;
  }

  @Computed
  get trimmedCleanText(): string {
    return this.item.cleanText.trim();
  }

  @Computed
  get trimmedRawText(): string {
    return this.item.rawText.trim();
  }

  @Computed
  get displayBodyText(): string {
    return this.trimmedCleanText.length > 0 ? this.trimmedCleanText : this.trimmedRawText;
  }

  @Computed
  get hasCleanedWrapperDiff(): boolean {
    return this.trimmedCleanText.length > 0 && this.trimmedCleanText !== this.trimmedRawText;
  }

  @Computed
  get effectiveModelBlocks(): OrbitRichBlockModel[] {
    if (!this.hasCleanedWrapperDiff && this.item.blocks.length > 0) {
      return this.item.blocks;
    }
    if (this.parsedCleanBlocks.length > 0) {
      return this.parsedCleanBlocks;
    }
    if (
      this.item.kind === 'direct_message' &&
      this.item.permissionContext === null &&
      this.item.blocks.length > 0
    ) {
      return this.item.blocks;
    }
    return [];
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
    this.store.triggerHapticPreset('selection');
    this.store.selectAgentOnHost(targetHost, targetAgent);
  }

  @Builder
  private renderHeaderRow(): void {
    Row({ space: OrbitTokens.SPACE_XS }) {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: this.isDeliveryFailure
            ? $r('app.media.ic_lucide_triangle_alert')
            : $r('app.media.ic_lucide_message_square_text'),
          iconSize: 12,
          iconColor: this.isDeliveryFailure
            ? ORBIT_COLOR.statusDanger
            : ORBIT_COLOR.accentPrimary
        })
          .accessibilityLevel('no')
      }
      .width(14)
      .height(OrbitTokens.LINE_HEIGHT_META)
      .flexShrink(0)
      .accessibilityLevel('no')

      Text(this.sourceLabel)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
        .lineHeight(OrbitTokens.LINE_HEIGHT_META)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      if (this.deliveryStatusLabel !== null) {
        Text(this.deliveryStatusLabel)
          .attributeModifier(
            orbitTextMeta(
              this.isDeliveryFailure ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.fgMuted
            )
          )
          .lineHeight(OrbitTokens.LINE_HEIGHT_META)
          .maxLines(1)
          .flexShrink(0)
      }

      if (this.canNavigateToSource()) {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_arrow_up_right'),
            iconSize: 11,
            iconColor: ORBIT_COLOR.fgMuted
          })
            .accessibilityLevel('no')
        }
        .width(12)
        .height(OrbitTokens.LINE_HEIGHT_META)
        .flexShrink(0)
        .accessibilityLevel('no')
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderBodyContent(): void {
    if (this.effectiveModelBlocks.length > 0 || this.displayBodyText.length > 0) {
      RichMarkdownView({
        modelBlocks: this.effectiveModelBlocks,
        fallbackText: this.displayBodyText,
        turnIndex: this.turnIndex,
        hostId: this.effectiveHostId,
        cwd: this.effectiveCwd
      })
    }
  }

  build() {
    if (this.resolvedVisibility === 'hidden') {
      // Hidden system/ack agent message renders nothing
    } else {
      // Both incoming delegated direct messages and inline agent cards render as left-aligned
      // hairline recessed surfaces (never impersonating human right-aligned StagePromptBubble).
      Column({ space: this.canNavigateToSource() ? 0 : OrbitTokens.SPACE_XS }) {
        if (this.canNavigateToSource()) {
          Column() {
            this.renderHeaderRow()
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .justifyContent(FlexAlign.Center)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .attributeModifier(AGENT_HEADER_PRESS_BG_MOD)
          .hoverEffect(HoverEffect.Highlight)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText($r('app.string.stage_from_source', this.sourceLabelText))
          .accessibilityDescription($r('app.string.action_open'))
          .onClick((): void => {
            this.navigateToSourceAgent();
          })

          Column() {
            this.renderBodyContent()
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
          .alignItems(HorizontalAlign.Start)
        } else {
          this.renderHeaderRow()
          this.renderBodyContent()
        }
      }
      .width('100%')
      .padding(this.canNavigateToSource() ? AGENT_CARD_PAD_NAVIGABLE : AGENT_CARD_PAD_STATIC)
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
