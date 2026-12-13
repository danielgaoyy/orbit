import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { formatProviderLabel } from '../../model/OrbitTypes';
import { ORBIT_COLOR, OrbitTokens, orbitInteractiveRowBg } from '../../theme/OrbitTokens';
import { OrbitIcon, OrbitSpinner } from './OrbitCommonControls';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import { OrbitSubagentAvatar } from './OrbitSubagentAvatar';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  shouldSuppressDrawerSwipeClick
} from '../shell/DrawerGestureLogic';
import {
  OrbitAgentListItemVariant,
  isAgentListItemActiveStatus,
  resolveAgentListStatusResource
} from '../../model/OrbitAgentDisplayModel';

export {
  OrbitAgentListItemVariant,
  OrbitSidebarRowDisplayState,
  buildProviderModelLabelIndex,
  isAgentAsyncWorkRunning,
  isAgentCardArchived,
  isAgentListItemActiveStatus,
  isAgentSessionInFlight,
  isAgentTimerOnlyWaiting,
  isAgentTimerOrBackgroundWaiting,
  isSidebarConversationEffectiveUnread,
  mapAgentCardToListStatus,
  mapAgentCardToSidebarRowStatus,
  mapBriefingStateToListStatus,
  mapCrewSubagentStatus,
  mapManagedSubagentCardStatus,
  mapProviderSubagentStatus,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveAgentListStatusResource,
  resolveCompactAgentModelLabel,
  resolveCompactAgentModelLabelFromIndex,
  resolveCompactModelLabelFromIndex,
  resolveCrewSubagentDepth,
  resolveCrewSubagentHostId,
  resolveCrewSubagentRowStatus,
  resolveSidebarRowDisplayState,
  resolveSubagentEffortDisplay
} from '../../model/OrbitAgentDisplayModel';

class OrbitA11yDescriptionModifier implements AttributeModifier<CommonAttribute> {
  private readonly desc: Resource | undefined;

  constructor(desc: Resource | undefined) {
    this.desc = desc;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    if (this.desc !== undefined) {
      instance.accessibilityDescription(this.desc);
    } else {
      instance.accessibilityDescription('');
    }
  }
}

const A11Y_DESC_NONE: OrbitA11yDescriptionModifier = new OrbitA11yDescriptionModifier(undefined);
const A11Y_DESC_APPROVAL: OrbitA11yDescriptionModifier = new OrbitA11yDescriptionModifier(
  $r('app.string.overview_subagentApprovalRequired')
);
const A11Y_DESC_FAILED: OrbitA11yDescriptionModifier = new OrbitA11yDescriptionModifier(
  $r('app.string.overview_subagentFailed')
);
const A11Y_DESC_WORKING: OrbitA11yDescriptionModifier = new OrbitA11yDescriptionModifier(
  $r('app.string.overview_subagentWorking')
);
const A11Y_DESC_TIMER: OrbitA11yDescriptionModifier = new OrbitA11yDescriptionModifier(
  $r('app.string.sidebar_timerArmed')
);
const A11Y_DESC_WORKTREE: OrbitA11yDescriptionModifier = new OrbitA11yDescriptionModifier(
  $r('app.string.workspace_isolation_worktree')
);

const CARD_BORDER_DANGER: BorderOptions = { width: 1, color: ORBIT_COLOR.statusDanger };
const CARD_BORDER_WARNING: BorderOptions = { width: 1, color: ORBIT_COLOR.statusWarning };
const CARD_BORDER_SELECTED: BorderOptions = { width: 1, color: ORBIT_COLOR.borderStrong };
const CARD_BORDER_DEFAULT: BorderOptions = { width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.borderDefault };
const ROW_BORDER_INDENTED: BorderOptions = { width: { left: 1 }, color: ORBIT_COLOR.hairline };
const ROW_BORDER_NONE: BorderOptions = { width: 0, color: Color.Transparent };
const INDENTED_ROW_RADIUS: BorderRadiuses = {
  topLeft: 0,
  topRight: OrbitTokens.RADIUS_XS,
  bottomLeft: 0,
  bottomRight: OrbitTokens.RADIUS_XS
};

/**
 * Canonical strict two-line agent list row / card primitive shared across Sidebar conversations,
 * Personal Agent Briefing cards/rows, Subagent Crew, Workspace Board peers, and Archived sessions.
 *
 * Strict 2-line grammar (zero third-line prose):
 * - Line 1 (14 fp Medium): single-line truncated title + optional trailing stat/count/elapsed (`tnum`).
 * - Line 2 (12 fp): `[ProviderIcon 11vp][Model][Effort] · [Status]` (model/fallback truncates first);
 *   degrades to `Agent · Status` when model is unknown/`default` or `depth >= 4`.
 */
@ComponentV2
export struct OrbitAgentListItem {
  @Param @Require title: string;
  @Param status: string = 'idle';
  @Param characterId: string = '';
  @Param avatarSeedKey: string = '';
  @Param avatarSizeVp: number = 0;
  @Param showStatusBadge: boolean = true;
  @Param leadingMode: string = 'avatar'; // 'avatar' | 'signal'

  @Param provider: string = '';
  @Param modelLabel: string = '';
  @Param effortLabel: string = '';
  @Param agentLabel: string = '';
  @Param depth: number = 0;
  @Param statusLabel: ResourceStr = '';
  @Param showStatusText: boolean = true;
  @Param tone: string = 'default'; // 'default' | 'warning' | 'danger'
  @Param secondaryMeta: string = '';
  @Param secondaryMetaEllipsisMode: EllipsisMode = EllipsisMode.CENTER;

  @Param titleTrailingText: ResourceStr = '';
  @Param diffAdditions: number = 0;
  @Param diffDeletions: number = 0;
  @Param isUnread: boolean = false;
  @Param isManualUnread: boolean = false;
  @Param hasArmedTimers: boolean = false;
  @Param isWorktree: boolean = false;

  @Param variant: OrbitAgentListItemVariant = 'row';
  @Param indentLevel: number = 0; // 0..5
  @Param compactHeader: boolean = false;
  @Param isSelected: boolean = false;
  @Param interactive: boolean = true;
  @Param surfaceColor: ResourceColor | undefined = undefined;
  @Param triggerHaptic: boolean = false;

  @BuilderParam trailingSlot?: () => void;
  @Event onItemClick: () => void = (): void => {};

  @Computed
  get clampedIndent(): number {
    if (this.indentLevel <= 0) {
      return 0;
    }
    if (this.indentLevel >= 5) {
      return 5;
    }
    return Math.floor(this.indentLevel);
  }

  @Computed
  get resolvedTone(): string {
    if (this.tone === 'warning' || this.tone === 'danger') {
      return this.tone;
    }
    if (this.status === 'awaiting_permission') {
      return 'warning';
    }
    if (this.status === 'failed') {
      return 'danger';
    }
    return 'default';
  }

  @Computed
  get resolvedAvatarSize(): number {
    if (this.avatarSizeVp > 0) {
      return this.avatarSizeVp;
    }
    return this.clampedIndent > 0 ? 20 : 24;
  }

  @Computed
  get effectiveSeed(): string {
    return this.avatarSeedKey.trim().length > 0 ? this.avatarSeedKey : this.title;
  }

  @Computed
  get trimmedProvider(): string {
    return this.provider.trim();
  }

  @Computed
  get trimmedModel(): string {
    return this.modelLabel.trim();
  }

  @Computed
  get trimmedEffort(): string {
    return this.effortLabel.trim();
  }

  @Computed
  get trimmedAgentLabel(): string {
    return this.agentLabel.trim();
  }

  @Computed
  get trimmedSecondaryMeta(): string {
    return this.secondaryMeta.trim();
  }

  @Computed
  get shouldShowModel(): boolean {
    const clean = this.trimmedModel;
    return clean.length > 0 && clean.toLowerCase() !== 'default' && this.depth < 4;
  }

  @Computed
  get resolvedAgentFallbackLabel(): ResourceStr {
    if (this.trimmedAgentLabel.length > 0) {
      return this.trimmedAgentLabel;
    }
    if (this.trimmedProvider.length > 0) {
      return formatProviderLabel(this.provider);
    }
    return $r('app.string.briefing_agentFallback');
  }

  @Computed
  get resolvedStatusResource(): ResourceStr {
    if (typeof this.statusLabel === 'string') {
      if (this.statusLabel.trim().length > 0) {
        return this.statusLabel;
      }
      return resolveAgentListStatusResource(this.status);
    }
    return this.statusLabel;
  }

  @Computed
  get statusTextColor(): ResourceColor {
    const t = this.resolvedTone;
    if (t === 'warning') {
      return ORBIT_COLOR.statusWarning;
    }
    if (t === 'danger') {
      return ORBIT_COLOR.statusDanger;
    }
    return ORBIT_COLOR.fgMuted;
  }

  @Computed
  get hasDiffStat(): boolean {
    return this.diffAdditions > 0 || this.diffDeletions > 0;
  }

  @Computed
  get hasTrailingLabel(): boolean {
    if (typeof this.titleTrailingText === 'string') {
      return this.titleTrailingText.trim().length > 0;
    }
    return true;
  }

  @Computed
  get hasTitleTrailing(): boolean {
    return this.hasDiffStat || this.hasTrailingLabel;
  }

  @Computed
  get rowBackgroundColor(): ResourceColor {
    if (this.resolvedTone === 'warning') {
      return ORBIT_COLOR.statusWarningSoft;
    }
    if (this.isSelected) {
      return ORBIT_COLOR.subtleSurface;
    }
    return Color.Transparent;
  }

  @Computed
  get cardBackgroundColor(): ResourceColor {
    return this.isSelected ? ORBIT_COLOR.subtleSurface : ORBIT_COLOR.listCard;
  }

  @Computed
  get cardBorderOptions(): BorderOptions {
    const t = this.resolvedTone;
    if (t === 'danger') {
      return CARD_BORDER_DANGER;
    }
    if (t === 'warning') {
      return CARD_BORDER_WARNING;
    }
    return this.isSelected ? CARD_BORDER_SELECTED : CARD_BORDER_DEFAULT;
  }

  @Computed
  get resolvedCutoutColor(): ResourceColor {
    if (this.surfaceColor !== undefined) {
      return this.surfaceColor;
    }
    if (this.variant === 'card') {
      return this.isSelected ? ORBIT_COLOR.subtleSurface : ORBIT_COLOR.listCard;
    }
    if (this.compactHeader) {
      return ORBIT_COLOR.listCard;
    }
    if (this.isSelected) {
      return ORBIT_COLOR.subtleSurface;
    }
    return ORBIT_COLOR.canvas;
  }

  @Computed
  get resolvedRowBorderRadius(): Length | BorderRadiuses {
    if (this.clampedIndent > 0) {
      return INDENTED_ROW_RADIUS;
    }
    return this.compactHeader ? OrbitTokens.RADIUS_SM : OrbitTokens.RADIUS_MD;
  }

  @Computed
  get showAvatarStatusBadge(): boolean {
    return this.showStatusBadge && !isAgentListItemActiveStatus(this.status);
  }

  @Computed
  get signalA11yModifier(): OrbitA11yDescriptionModifier {
    if (this.leadingMode !== 'signal' || this.showStatusText) {
      return A11Y_DESC_NONE;
    }
    if (this.status === 'awaiting_permission') {
      return A11Y_DESC_APPROVAL;
    }
    if (this.status === 'failed') {
      return A11Y_DESC_FAILED;
    }
    if (this.status === 'running') {
      return A11Y_DESC_WORKING;
    }
    if (this.hasArmedTimers) {
      return A11Y_DESC_TIMER;
    }
    if (this.isWorktree) {
      return A11Y_DESC_WORKTREE;
    }
    return A11Y_DESC_NONE;
  }

  private handleItemClick(): void {
    if (!this.interactive || shouldSuppressDrawerSwipeClick()) {
      return;
    }
    if (this.triggerHaptic) {
      orbitRuntime().triggerHapticPreset('selection');
    }
    this.onItemClick();
  }

  @Builder
  private renderLeadingVisual() {
    if (this.leadingMode === 'signal') {
      Row() {
        if (this.status === 'awaiting_permission') {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(ORBIT_COLOR.statusWarning)
        } else if (this.status === 'failed') {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(ORBIT_COLOR.statusDanger)
        } else if (this.status === 'running') {
          OrbitSpinner({
            spinnerSize: 13,
            tone: 'secondary'
          })
        } else if (this.isUnread && this.isManualUnread) {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(ORBIT_COLOR.unreadBadge)
        } else if (this.hasArmedTimers) {
          SymbolGlyph($r('sys.symbol.alarm'))
            .fontSize(13)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.fgMuted])
            .minFontScale(1)
            .maxFontScale(1)
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
        } else if (this.isUnread) {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(ORBIT_COLOR.unreadBadge)
        } else if (this.isWorktree) {
          OrbitIcon({
            icon: OrbitGlyph.GIT_BRANCH,
            iconSize: 12,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
      }
      .width(OrbitTokens.SPACE_LG)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .flexShrink(0)
      .accessibilityLevel('no-hide-descendants')
    } else {
      OrbitSubagentAvatar({
        characterId: this.characterId,
        seedKey: this.effectiveSeed,
        status: this.status,
        avatarSize: this.resolvedAvatarSize,
        showStatusBadge: this.showAvatarStatusBadge,
        cutoutColor: this.resolvedCutoutColor
      })
        .accessibilityLevel('no-hide-descendants')
    }
  }

  @Builder
  private renderTitleLine() {
    // Line 1: 14 fp Medium single-line title + optional compact trailing stat/count/elapsed
    Row({ space: OrbitTokens.SPACE_SM }) {
      if (this.leadingMode === 'signal') {
        this.renderLeadingVisual()
      }

      Text(this.title)
        .fontSize(OrbitTokens.FONT_SUBHEAD)
        .fontWeight(FontWeight.Medium)
        .fontColor(ORBIT_COLOR.fgPrimary)
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      if (this.hasTitleTrailing) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          if (this.diffAdditions > 0) {
            Text(`+${this.diffAdditions}`)
              .fontSize(OrbitTokens.FONT_META)
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .fontFeature('"tnum" 1')
              .fontColor(ORBIT_COLOR.statusDirect)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
          }
          if (this.diffDeletions > 0) {
            Text(`-${this.diffDeletions}`)
              .fontSize(OrbitTokens.FONT_META)
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .fontFeature('"tnum" 1')
              .fontColor(ORBIT_COLOR.statusDanger)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
          }
          if (this.hasTrailingLabel) {
            Text(this.titleTrailingText)
              .fontSize(OrbitTokens.FONT_META)
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .fontFeature('"tnum" 1')
              .fontColor(this.isSelected ? ORBIT_COLOR.fgSecondary : ORBIT_COLOR.fgMuted)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
          }
        }
        .flexShrink(0)
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderMetaLine() {
    // Line 2: 12 fp [ProviderIcon 11vp][Model][Effort] (optional · [Status]) (optional · [secondaryMeta])
    Row({ space: OrbitTokens.SPACE_XS }) {
      if (this.trimmedProvider.length > 0) {
        OrbitProviderBrandIcon({
          provider: this.provider,
          iconSize: 11
        })
          .flexShrink(0)
          .accessibilityLevel('no')
      }

      if (this.shouldShowModel) {
        Text(this.trimmedModel)
          .fontSize(OrbitTokens.FONT_META)
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(2)

        if (this.trimmedEffort.length > 0) {
          Text(this.trimmedEffort)
            .fontSize(OrbitTokens.FONT_META)
            .fontColor(ORBIT_COLOR.fgMuted)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
        }
      } else {
        Text(this.resolvedAgentFallbackLabel)
          .fontSize(OrbitTokens.FONT_META)
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(2)
      }

      if (this.showStatusText) {
        Text('·') // i18n-ignore
          .fontSize(OrbitTokens.FONT_META)
          .fontColor(ORBIT_COLOR.fgFaint)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .flexShrink(0)
          .accessibilityLevel('no')

        Text(this.resolvedStatusResource)
          .fontSize(OrbitTokens.FONT_META)
          .fontWeight(this.resolvedTone === 'warning' ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.statusTextColor)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
      }

      if (this.trimmedSecondaryMeta.length > 0) {
        Text('·') // i18n-ignore
          .fontSize(OrbitTokens.FONT_META)
          .fontColor(ORBIT_COLOR.fgFaint)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .flexShrink(0)
          .accessibilityLevel('no')

        Text(this.trimmedSecondaryMeta)
          .fontSize(OrbitTokens.FONT_META)
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(this.secondaryMetaEllipsisMode)
          .flexShrink(2)
      }
    }
    .width('100%')
    .padding(
      this.leadingMode === 'signal'
        ? { left: OrbitTokens.SPACE_LG + OrbitTokens.SPACE_SM }
        : { left: 0 }
    )
    .alignItems(VerticalAlign.Center)
    .clip(true)
  }

  @Builder
  private renderTwoLineContent() {
    if (this.leadingMode === 'signal') {
      Column({ space: OrbitTokens.SPACE_MICRO }) {
        this.renderTitleLine()
        this.renderMetaLine()
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    } else {
      Row({ space: OrbitTokens.SPACE_SM }) {
        this.renderLeadingVisual()

        Column({ space: OrbitTokens.SPACE_MICRO }) {
          this.renderTitleLine()
          this.renderMetaLine()
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)
    }
  }

  @Builder
  private renderRowInner() {
    Row() {
      this.renderTwoLineContent()
    }
    .layoutWeight(1)
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilitySelected(this.isSelected)
    .attributeModifier(this.signalA11yModifier)

    if (this.trailingSlot !== undefined) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        this.trailingSlot()
      }
      .flexShrink(0)
      .alignItems(VerticalAlign.Center)
    }
  }

  build() {
    if (this.variant === 'card') {
      if (this.interactive) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          this.renderRowInner()
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .borderRadius(OrbitTokens.RADIUS_LG)
        .attributeModifier(
          orbitInteractiveRowBg(this.cardBackgroundColor, ORBIT_COLOR.headerBtnPressed, true)
        )
        .shadow(ShadowStyle.OUTER_DEFAULT_XS)
        .hoverEffect(HoverEffect.Highlight)
        .border(this.cardBorderOptions)
        .alignItems(VerticalAlign.Center)
        .accessibilitySelected(this.isSelected)
        .onClick((): void => {
          this.handleItemClick();
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      } else {
        Row({ space: OrbitTokens.SPACE_SM }) {
          this.renderRowInner()
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .borderRadius(OrbitTokens.RADIUS_LG)
        .attributeModifier(
          orbitInteractiveRowBg(this.cardBackgroundColor, ORBIT_COLOR.headerBtnPressed, false)
        )
        .shadow(ShadowStyle.OUTER_DEFAULT_XS)
        .hoverEffect(HoverEffect.None)
        .border(this.cardBorderOptions)
        .alignItems(VerticalAlign.Center)
        .accessibilitySelected(this.isSelected)
      }
    } else {
      Row() {
        if (this.interactive) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            this.renderRowInner()
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding(
            this.compactHeader
              ? { left: 0, right: 0, top: 0, bottom: 0 }
              : {
                left: this.clampedIndent > 0 ? OrbitTokens.SPACE_MD : OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: 6,
                bottom: 6
              }
          )
          .attributeModifier(
            orbitInteractiveRowBg(
              this.compactHeader ? Color.Transparent : this.rowBackgroundColor,
              ORBIT_COLOR.headerBtnPressed,
              true
            )
          )
          .hoverEffect(HoverEffect.Highlight)
          .borderRadius(this.resolvedRowBorderRadius)
          .border(this.clampedIndent > 0 ? ROW_BORDER_INDENTED : ROW_BORDER_NONE)
          .alignItems(VerticalAlign.Center)
          .accessibilitySelected(this.isSelected)
          .onClick((): void => {
            this.handleItemClick();
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
        } else {
          Row({ space: OrbitTokens.SPACE_SM }) {
            this.renderRowInner()
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding(
            this.compactHeader
              ? { left: 0, right: 0, top: 0, bottom: 0 }
              : {
                left: this.clampedIndent > 0 ? OrbitTokens.SPACE_MD : OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: 6,
                bottom: 6
              }
          )
          .attributeModifier(
            orbitInteractiveRowBg(
              this.compactHeader ? Color.Transparent : this.rowBackgroundColor,
              ORBIT_COLOR.headerBtnPressed,
              false
            )
          )
          .hoverEffect(HoverEffect.None)
          .borderRadius(this.resolvedRowBorderRadius)
          .border(this.clampedIndent > 0 ? ROW_BORDER_INDENTED : ROW_BORDER_NONE)
          .alignItems(VerticalAlign.Center)
          .accessibilitySelected(this.isSelected)
        }
      }
      .width('100%')
      .padding({ left: this.clampedIndent * OrbitTokens.SPACE_MD })
    }
  }
}
