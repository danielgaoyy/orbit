import { LengthMetrics } from '@kit.ArkUI';
import {
  AgentCardDto,
  BriefingDecisionDto,
  BriefingHostDto,
  BriefingWaitItemDto,
  HostDetailDto,
  PersonalAgentActivityEntryDto,
  PersonalAgentBriefingDto,
  formatProviderLabel
} from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitPersonalAgentStore } from '../../model/stores/OrbitPersonalAgentStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitInteractiveRowBg,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitDisclosureChevron,
  OrbitHeaderIconButton,
  OrbitSheetHeader,
  OrbitSpinner
} from '../common/OrbitCommonControls';
import {
  OrbitAgentListItem,
  buildProviderModelLabelIndex,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveCompactAgentModelLabelFromIndex
} from '../common/OrbitAgentListItem';
import {
  OrbitAvatarSeedKeyed,
  OrbitSubagentAvatarAsset,
  assignSubagentCharacters
} from '../common/OrbitSubagentAvatar';
import {
  FrozenBatchApprovalTarget,
  InProgressPaginationResult,
  PartitionedBriefingWorker,
  PartitionedBriefingWorkers,
  PersonalAgentIdentityRef,
  SinceLastVisitSummary,
  briefingWorkerKey,
  computeSinceLastVisitSummary,
  filterActivityForPersonalAgent,
  formatBriefingElapsedResource,
  formatWaitCountdownResource,
  paginateInProgressWorkers,
  partitionBriefingWorkers,
  selectConfirmedArchivableWorkers,
  snapshotBatchApprovalTargets
} from './PersonalAgentBriefingModel';
import {
  OrbitPullRefreshController,
  settleSettingsPullRefreshWork
} from '../settings/OrbitSettingsNavModel';

const DEFAULT_VISIBLE_WORKERS: number = 5;
const DEFAULT_VISIBLE_WAITING: number = 3;
const DEFAULT_VISIBLE_ACTIVITY: number = 5;

const HIT_ICON_36_REGION: Rectangle = {
  x: -2,
  y: -2,
  width: OrbitTokens.HIT_COMPACT,
  height: OrbitTokens.HIT_COMPACT
};

const HIT_PILL_32_REGION: Rectangle = {
  x: 0,
  y: -4,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

const HIT_PILL_36_REGION: Rectangle = {
  x: 0,
  y: -2,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

interface BriefingAvatarSeedItem extends OrbitAvatarSeedKeyed {
  readonly key: string;
  readonly agentId: string;
}

interface BriefingHostLookupIndex {
  readonly agentsByHost: Map<string, Map<string, AgentCardDto>>;
  readonly modelIndexByHost: Map<string, Map<string, Map<string, string>>>;
}

interface ProjectedNeedsYouItem {
  readonly key: string;
  readonly decision: BriefingDecisionDto;
  readonly title: string;
  readonly status: string;
  readonly tone: string;
  readonly characterId: string;
  readonly provider: string;
  readonly modelLabel: string;
  readonly effortLabel: string;
  readonly agentLabel: string;
  readonly statusLabel: Resource;
  readonly secondaryMeta: string;
  readonly elapsedText: ResourceStr;
  readonly riskLevelTrimmed: string;
  readonly riskBadgeLabel: Resource;
  readonly riskBadgeFg: ResourceColor;
  readonly riskBadgeBg: ResourceColor;
  readonly summaryText: string;
  readonly hasRecommendation: boolean;
  readonly recIsDeny: boolean;
  readonly recReasonText: string;
  readonly hasPermissionActions: boolean;
  readonly isPlan: boolean;
}

interface ProjectedBriefingWorkerItem {
  readonly rowKey: string;
  readonly hostId: string;
  readonly agentId: string;
  readonly title: string;
  readonly status: string;
  readonly characterId: string;
  readonly provider: string;
  readonly modelLabel: string;
  readonly effortLabel: string;
  readonly agentLabel: string;
  readonly secondaryMeta: string;
  readonly elapsedText: ResourceStr;
  readonly indentLevel: number;
  readonly depth: number;
}

interface ProjectedWaitingItem {
  readonly key: string;
  readonly item: BriefingWaitItemDto;
  readonly symbol: Resource;
  readonly iconColor: ResourceColor;
  readonly hasCountdown: boolean;
  readonly countdownText: ResourceStr;
  readonly detailText: string;
}

interface ProjectedActivityItem {
  readonly key: string;
  readonly entryKey: string;
  readonly entry: PersonalAgentActivityEntryDto;
  readonly isDeny: boolean;
  readonly elapsedText: ResourceStr;
  readonly actorLabel: Resource;
  readonly reasonText: string;
  readonly expandable: boolean;
  readonly hasAgentLink: boolean;
}

interface BriefingFlatRow {
  readonly key: string;
  readonly kind: string;
  readonly topGapVp: number;
  readonly needsYou: ProjectedNeedsYouItem | null;
  readonly worker: ProjectedBriefingWorkerItem | null;
  readonly waiting: ProjectedWaitingItem | null;
  readonly activity: ProjectedActivityItem | null;
  readonly sectionId: string;
  readonly expanded: boolean;
  readonly hiddenCount: number;
}

function makeFlatRow(
  key: string,
  kind: string,
  topGapVp: number,
  needsYou: ProjectedNeedsYouItem | null = null,
  worker: ProjectedBriefingWorkerItem | null = null,
  waiting: ProjectedWaitingItem | null = null,
  activity: ProjectedActivityItem | null = null,
  sectionId: string = '',
  expanded: boolean = false,
  hiddenCount: number = 0
): BriefingFlatRow {
  return {
    key: key,
    kind: kind,
    topGapVp: topGapVp,
    needsYou: needsYou,
    worker: worker,
    waiting: waiting,
    activity: activity,
    sectionId: sectionId,
    expanded: expanded,
    hiddenCount: hiddenCount
  };
}

function isHighRiskLevel(riskLevel: string | null): boolean {
  if (riskLevel === null) {
    return false;
  }
  const lower = riskLevel.trim().toLowerCase();
  return lower === 'high' || lower === 'critical';
}

function resolveRiskBadgeResource(riskLevel: string | null): Resource {
  const lower = (riskLevel ?? '').trim().toLowerCase();
  if (lower === 'critical') {
    return $r('app.string.approval_criticalRisk');
  }
  if (lower === 'high') {
    return $r('app.string.approval_highRisk');
  }
  if (lower === 'medium') {
    return $r('app.string.approval_mediumRisk');
  }
  return $r('app.string.briefing_lowRisk');
}

function resolveRiskBadgeTextColor(riskLevel: string | null): ResourceColor {
  const lower = (riskLevel ?? '').trim().toLowerCase();
  if (lower === 'critical' || lower === 'high') {
    return ORBIT_COLOR.statusDanger;
  }
  if (lower === 'medium') {
    return ORBIT_COLOR.statusWarning;
  }
  return ORBIT_COLOR.statusDirect;
}

function resolveRiskBadgeBgColor(riskLevel: string | null): ResourceColor {
  const lower = (riskLevel ?? '').trim().toLowerCase();
  if (lower === 'critical' || lower === 'high') {
    return ORBIT_COLOR.statusDangerSoft;
  }
  if (lower === 'medium') {
    return ORBIT_COLOR.statusWarningSoft;
  }
  return ORBIT_COLOR.statusDirectSoft;
}

function resolveActorLabelResource(actor: string): Resource {
  if (actor === 'personal_agent') {
    return $r('app.string.briefing_actorPersonalAgent');
  }
  if (actor === 'guardian_tier1') {
    return $r('app.string.briefing_actorGuardian');
  }
  return $r('app.string.briefing_actorRule');
}

function resolveBriefingTemplateId(row: BriefingFlatRow): string {
  if (
    row.kind === 'needs_you_card' ||
    row.kind === 'worker_row' ||
    row.kind === 'waiting_row' ||
    row.kind === 'activity_row' ||
    row.kind === 'show_more'
  ) {
    return row.kind;
  }
  return '';
}

@ComponentV2
struct BriefingNeedsYouCardView {
  @Param @Require item: ProjectedNeedsYouItem;
  @Event onOpenSession: () => void = (): void => {};
  @Event onOpenDiff: () => void = (): void => {};
  @Event onResolveDecision: (decision: string) => void = (_decision: string): void => {};
  @Event onOpenAction: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToRecycle(): void {}

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      OrbitAgentListItem({
        variant: 'row',
        compactHeader: true,
        title: this.item.title,
        status: this.item.status,
        tone: this.item.tone,
        characterId: this.item.characterId,
        avatarSeedKey: this.item.decision.agent_id,
        provider: this.item.provider,
        modelLabel: this.item.modelLabel,
        effortLabel: this.item.effortLabel,
        agentLabel: this.item.agentLabel,
        statusLabel: this.item.statusLabel,
        secondaryMeta: this.item.secondaryMeta,
        titleTrailingText: this.item.elapsedText,
        surfaceColor: ORBIT_COLOR.listCard,
        triggerHaptic: true,
        onItemClick: (): void => {
          this.onOpenSession();
        }
      })

      Column({ space: OrbitTokens.SPACE_SM }) {
        if (this.item.riskLevelTrimmed.length > 0) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Text(this.item.riskBadgeLabel)
              .attributeModifier(orbitTextMeta(this.item.riskBadgeFg, FontWeight.Medium))
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: OrbitTokens.SPACE_MICRO,
                bottom: OrbitTokens.SPACE_MICRO
              })
              .borderRadius(OrbitTokens.RADIUS_XS)
              .backgroundColor(this.item.riskBadgeBg)
          }
          .width('100%')
        }

        if (this.item.summaryText.length > 0) {
          Text(this.item.summaryText)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }

        if (this.item.hasRecommendation) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            SymbolGlyph($r('sys.symbol.AI_person'))
              .fontSize(13)
              .minFontScale(1)
              .maxFontScale(1)
              .fontWeight(FontWeight.Normal)
              .fontColor([ORBIT_COLOR.iconPrimary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
              .accessibilityLevel('no')

            Column({ space: OrbitTokens.SPACE_MICRO }) {
              Text(
                this.item.recIsDeny
                  ? $r('app.string.briefing_paRecommendDeny')
                  : $r('app.string.briefing_paRecommendAllow')
              )
                .attributeModifier(
                  orbitTextMeta(
                    this.item.recIsDeny ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.statusDirect,
                    FontWeight.Medium
                  )
                )
              if (this.item.recReasonText.length > 0) {
                Text(this.item.recReasonText)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_SM)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .backgroundColor(ORBIT_COLOR.recessed)
          .alignItems(VerticalAlign.Top)
        }

        Flex({
          wrap: FlexWrap.Wrap,
          justifyContent: FlexAlign.End,
          space: {
            main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
            cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
          }
        }) {
          Button($r('app.string.briefing_openDiffPreview'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface))
            .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .responseRegion(HIT_PILL_36_REGION)
            .hoverEffect(HoverEffect.Highlight)
            .onClick((): void => {
              this.onOpenDiff();
            })

          if (this.item.hasPermissionActions) {
            Button($r('app.string.approval_deny'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(ORBIT_COLOR.statusDanger, ORBIT_COLOR.statusDangerSoft))
              .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .responseRegion(HIT_PILL_36_REGION)
              .hoverEffect(HoverEffect.Highlight)
              .onClick((): void => {
                this.onResolveDecision('deny');
              })

            Button($r('app.string.approval_allow'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
              .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .responseRegion(HIT_PILL_36_REGION)
              .hoverEffect(HoverEffect.Highlight)
              .onClick((): void => {
                this.onResolveDecision('allow');
              })
          }

          Button(
            this.item.isPlan
              ? $r('app.string.briefing_reviewAction')
              : $r('app.string.briefing_viewAction'),
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
            .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .responseRegion(HIT_PILL_36_REGION)
            .hoverEffect(HoverEffect.Highlight)
            .onClick((): void => {
              this.onOpenAction();
            })
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding(OrbitTokens.SPACE_MD)
    .borderRadius(OrbitTokens.RADIUS_XL)
    .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
    .alignItems(HorizontalAlign.Start)
  }
}

@ComponentV2
struct BriefingWaitingRowView {
  @Param @Require row: ProjectedWaitingItem;
  @Event onSelect: () => void = (): void => {};

  aboutToRecycle(): void {}

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      SymbolGlyph(this.row.symbol)
        .fontSize(14)
        .minFontScale(1)
        .maxFontScale(1)
        .fontWeight(FontWeight.Normal)
        .fontColor([this.row.iconColor])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .flexShrink(0)
        .accessibilityLevel('no')

      Column({ space: OrbitTokens.SPACE_MICRO }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Text(this.row.item.title)
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (this.row.hasCountdown) {
            Text(this.row.countdownText)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .flexShrink(0)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.row.detailText.length > 0) {
          Text(this.row.detailText)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_SM,
      right: OrbitTokens.SPACE_SM,
      top: OrbitTokens.SPACE_SM,
      bottom: OrbitTokens.SPACE_SM
    })
    .borderRadius(OrbitTokens.RADIUS_MD)
    .attributeModifier(orbitInteractiveRowBg(ORBIT_COLOR.recessed, ORBIT_COLOR.headerBtnPressed, true))
    .hoverEffect(HoverEffect.Highlight)
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .onClick((): void => {
      this.onSelect();
    })
  }
}

@ComponentV2
struct BriefingActivityRowView {
  @Param @Require row: ProjectedActivityItem;
  @Param isExpanded: boolean = false;
  @Param reducedMotion: boolean = false;
  @Event onToggleExpand: () => void = (): void => {};
  @Event onOpenSession: () => void = (): void => {};

  aboutToRecycle(): void {}

  @Builder
  private renderInner() {
    SymbolGlyph(this.row.isDeny ? $r('sys.symbol.xmark') : $r('sys.symbol.checkmark'))
      .fontSize(13)
      .minFontScale(1)
      .maxFontScale(1)
      .fontWeight(FontWeight.Medium)
      .fontColor([this.row.isDeny ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.statusDirect])
      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      .margin({ top: OrbitTokens.SPACE_MICRO })
      .flexShrink(0)
      .accessibilityLevel('no')

    Column({ space: OrbitTokens.SPACE_MICRO }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Text(this.row.entry.agent_title)
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        Text(this.row.elapsedText)
          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgFaint))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .flexShrink(0)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Text(this.row.entry.summary)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

      Row({ space: OrbitTokens.SPACE_XS }) {
        Text(
          this.row.isDeny
            ? $r('app.string.briefing_decisionDenied')
            : $r('app.string.briefing_decisionAllowed')
        )
          .attributeModifier(
            orbitTextMeta(
              this.row.isDeny ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.statusDirect,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .flexShrink(0)

        Text('·') // i18n-ignore
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
          .flexShrink(0)
          .accessibilityLevel('no')

        Text(this.row.actorLabel)
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)

    if (this.row.hasAgentLink) {
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.arrow_up_right'))
          .fontSize(13)
          .minFontScale(1)
          .maxFontScale(1)
          .fontWeight(FontWeight.Normal)
          .fontColor([ORBIT_COLOR.fgMuted])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .accessibilityLevel('no')
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .padding(0)
      .responseRegion(HIT_ICON_36_REGION)
      .backgroundColor(Color.Transparent)
      .hoverEffect(HoverEffect.Highlight)
      .accessibilityText($r('app.string.briefing_openSession'))
      .flexShrink(0)
      .onClick((): void => {
        this.onOpenSession();
      })
    }
  }

  build() {
    if (this.row.expandable) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          this.renderInner()
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)

        if (this.isExpanded) {
          Text(this.row.reasonText)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .padding({ left: OrbitTokens.SPACE_SECTION, top: OrbitTokens.SPACE_MICRO })
            .width('100%')
            .transition(OrbitTheme.disclosureTransition(this.reducedMotion))
        }
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .attributeModifier(
        orbitInteractiveRowBg(
          this.isExpanded ? ORBIT_COLOR.recessed : Color.Transparent,
          ORBIT_COLOR.headerBtnPressed,
          true
        )
      )
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        this.onToggleExpand();
      })
    } else {
      Row({ space: OrbitTokens.SPACE_SM }) {
        this.renderInner()
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .backgroundColor(Color.Transparent)
      .hoverEffect(HoverEffect.None)
      .alignItems(VerticalAlign.Top)
    }
  }
}

@ComponentV2
export struct PersonalAgentBriefingPanel {
  @Param embedded: boolean = false;
  @Event onClose: () => void = (): void => {};

  @Local private awayBannerDismissed: boolean = false;
  @Local private showAllInProgress: boolean = false;
  @Local private showAllWaiting: boolean = false;
  @Local private showAllCompleted: boolean = false;
  @Local private showAllActivity: boolean = false;
  @Local private collapsedNeedsYou: boolean = false;
  @Local private collapsedInProgress: boolean = false;
  @Local private collapsedWaiting: boolean = false;
  @Local private collapsedCompleted: boolean = false;
  @Local private collapsedHandled: boolean = false;
  @Local private collapsedHosts: boolean = false;
  @Local private expandedActivityKeys: string[] = [];
  @Local private isRefreshing: boolean = false;
  @Local private batchApproving: boolean = false;
  @Local private timeAnchorMs: number = Date.now();

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  @Local private personalAgentStore: OrbitPersonalAgentStore = orbitRuntime().personalAgentStore;
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();

  aboutToAppear(): void {
    this.timeAnchorMs = Date.now();
    // Reuse fresh briefing without scheduling a trailing duplicate RPC when entering PA + mounting panel.
    this.store.ensureFreshPersonalAgentBriefing();
    const pa = this.personalAgentRef;
    if (pa !== null) {
      this.store.refreshPersonalAgentActivity(pa.hostId, 50, null, false);
    } else if (this.store.primaryRouterHostId.length > 0) {
      this.store.refreshPersonalAgentActivity(this.store.primaryRouterHostId, 50, null, false);
    }
  }

  aboutToDisappear(): void {
    // Presentation container unmount (e.g., resizing 1023 <-> 1024 vp while staying in the same PA)
    // MUST ONLY clean up local component timers and NEVER overwrite `sinceLastVisitMs`.
    this.pullRefreshCtrl.unmount();
    this.isRefreshing = false;
  }

  @Monitor('fleetStore.selectedHostId', 'personalAgentStore.primaryRouterHostId')
  onBriefingScopeChanged(_mon: IMonitor): void {
    const scope = `${this.fleetStore.selectedHostId}::${this.personalAgentStore.primaryRouterHostId}`;
    if (this.pullRefreshCtrl.onScopeChanged(scope)) {
      this.isRefreshing = false;
    }
  }

  @Monitor('personalAgentStore.briefing', 'personalAgentStore.activity', 'fleetStore.hostDetailRevision')
  onBriefingSnapshotUpdated(_mon: IMonitor): void {
    this.timeAnchorMs = Date.now();
  }

  @Computed
  get bodyHorizontalPad(): number {
    return this.embedded ? OrbitTokens.SPACE_MD : OrbitTokens.SPACE_LG;
  }

  @Computed
  get briefingData(): PersonalAgentBriefingDto | null {
    return this.personalAgentStore.briefing;
  }

  @Computed
  get personalAgentRef(): PersonalAgentIdentityRef | null {
    const pa = this.briefingData?.personal_agent ?? null;
    if (pa !== null && pa.host_id.length > 0 && pa.agent_id.length > 0) {
      return { hostId: pa.host_id, agentId: pa.agent_id };
    }
    if (this.fleetStore.selectedHostId.length > 0 && this.store.selectedAgentId.length > 0) {
      return { hostId: this.fleetStore.selectedHostId, agentId: this.store.selectedAgentId };
    }
    return null;
  }

  @Computed
  get needsYouItems(): BriefingDecisionDto[] {
    return this.briefingData?.needs_you ?? [];
  }

  @Computed
  get batchEligibleItems(): BriefingDecisionDto[] {
    const out: BriefingDecisionDto[] = [];
    const list = this.needsYouItems;
    for (let i = 0; i < list.length; i += 1) {
      const item = list[i];
      if (
        item.batch_eligible &&
        !item.human_only &&
        item.kind === 'permission' &&
        item.request_id !== null &&
        item.request_id.length > 0
      ) {
        out.push(item);
      }
    }
    return out;
  }

  @Computed
  get hostLookupIndex(): BriefingHostLookupIndex {
    const _rev = this.fleetStore.hostDetailRevision;
    const agentsByHost = new Map<string, Map<string, AgentCardDto>>();
    const modelIndexByHost = new Map<string, Map<string, Map<string, string>>>();
    if (_rev < 0) {
      return { agentsByHost: agentsByHost, modelIndexByHost: modelIndexByHost };
    }
    const allDetails = this.fleetStore.getAllCachedHostDetails();
    allDetails.forEach((detail: HostDetailDto, hostId: string): void => {
      const agentMap = new Map<string, AgentCardDto>();
      const agents = detail.agents ?? [];
      for (let i = 0; i < agents.length; i += 1) {
        agentMap.set(agents[i].agent_id, agents[i]);
      }
      agentsByHost.set(hostId, agentMap);
      modelIndexByHost.set(hostId, buildProviderModelLabelIndex(detail.provider_catalogs ?? []));
    });
    return { agentsByHost: agentsByHost, modelIndexByHost: modelIndexByHost };
  }

  @Computed
  get partitionedWorkers(): PartitionedBriefingWorkers {
    const _rev = this.fleetStore.hostDetailRevision;
    const b = this.briefingData;
    const hostDetails = _rev >= 0
      ? this.fleetStore.getAllCachedHostDetails()
      : new Map<string, HostDetailDto>();
    return partitionBriefingWorkers(
      b !== null ? b.missions : [],
      b !== null ? b.other_active : [],
      this.needsYouItems,
      hostDetails,
      b !== null ? (b.waiting ?? []) : []
    );
  }

  @Computed
  get inProgressPage(): InProgressPaginationResult {
    return paginateInProgressWorkers(
      this.partitionedWorkers.runningMissionWorkers,
      this.partitionedWorkers.runningOtherWorkers,
      this.showAllInProgress,
      DEFAULT_VISIBLE_WORKERS
    );
  }

  @Computed
  get waitingItems(): BriefingWaitItemDto[] {
    return this.briefingData?.waiting ?? [];
  }

  @Computed
  get hostItems(): BriefingHostDto[] {
    return this.briefingData?.hosts ?? [];
  }

  @Computed
  get filteredActivity(): PersonalAgentActivityEntryDto[] {
    return filterActivityForPersonalAgent(
      this.personalAgentStore.activity,
      this.briefingData,
      this.personalAgentRef
    );
  }

  @Computed
  get sinceLastVisit(): SinceLastVisitSummary {
    return computeSinceLastVisitSummary(
      this.briefingData,
      this.filteredActivity,
      this.personalAgentStore.sinceLastVisitMs
    );
  }

  @Computed
  get characterByKey(): Map<string, OrbitSubagentAvatarAsset> {
    const seen = new Set<string>();
    const seeds: BriefingAvatarSeedItem[] = [];
    const pushSeed = (hostId: string, agentId: string): void => {
      const k = briefingWorkerKey(hostId, agentId);
      if (!seen.has(k)) {
        seen.add(k);
        seeds.push({ key: k, agentId: agentId });
      }
    };
    for (let i = 0; i < this.needsYouItems.length; i += 1) {
      pushSeed(this.needsYouItems[i].host_id, this.needsYouItems[i].agent_id);
    }
    const b = this.briefingData;
    if (b !== null) {
      for (let i = 0; i < b.missions.length; i += 1) {
        const m = b.missions[i];
        pushSeed(m.root.host_id, m.root.agent_id);
        for (let j = 0; j < m.workers.length; j += 1) {
          pushSeed(m.workers[j].host_id, m.workers[j].agent_id);
        }
      }
      for (let i = 0; i < b.other_active.length; i += 1) {
        pushSeed(b.other_active[i].host_id, b.other_active[i].agent_id);
      }
    }
    return assignSubagentCharacters(
      seeds,
      (entry: BriefingAvatarSeedItem): string => entry.agentId
    );
  }

  private lookupAgentCard(index: BriefingHostLookupIndex, hostId: string, agentId: string): AgentCardDto | null {
    const map = index.agentsByHost.get(hostId);
    if (map === undefined) {
      return null;
    }
    return map.get(agentId) ?? null;
  }

  private lookupModelLabel(
    index: BriefingHostLookupIndex,
    hostId: string,
    agent: AgentCardDto | null
  ): string {
    if (agent === null) {
      return '';
    }
    const modelMap = index.modelIndexByHost.get(hostId);
    return resolveCompactAgentModelLabelFromIndex(
      agent,
      modelMap !== undefined ? modelMap : new Map<string, Map<string, string>>()
    );
  }

  private projectWorkerList(
    prefix: string,
    items: readonly PartitionedBriefingWorker[],
    index: BriefingHostLookupIndex,
    charMap: Map<string, OrbitSubagentAvatarAsset>,
    multiHost: boolean,
    nowMs: number
  ): ProjectedBriefingWorkerItem[] {
    const out: ProjectedBriefingWorkerItem[] = [];
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i];
      const w = item.worker;
      const live = this.lookupAgentCard(index, w.host_id, w.agent_id);
      const asset = charMap.get(briefingWorkerKey(w.host_id, w.agent_id));
      const trimmedTitle = w.title.trim();
      const fallbackLabel = resolveAgentFallbackLabel(live);
      out.push({
        rowKey: `${prefix}_${item.key}`,
        hostId: w.host_id,
        agentId: w.agent_id,
        title: trimmedTitle.length > 0 ? trimmedTitle : w.agent_id,
        status: item.status,
        characterId: asset !== undefined ? asset.id : '',
        provider: live !== null ? live.provider : w.provider,
        modelLabel: this.lookupModelLabel(index, w.host_id, live),
        effortLabel: resolveAgentEffortDisplay(live),
        agentLabel: fallbackLabel.length > 0 ? fallbackLabel : formatProviderLabel(w.provider),
        secondaryMeta: multiHost && (item.parentHostId === null || w.host_id !== item.parentHostId)
          ? w.host_name
          : '',
        elapsedText: formatBriefingElapsedResource(w.updated_at_ms, nowMs),
        indentLevel: item.indentLevel,
        depth: item.depth
      });
    }
    return out;
  }

  @Computed
  get projectedNeedsYou(): ProjectedNeedsYouItem[] {
    const list = this.needsYouItems;
    if (list.length === 0) {
      return [];
    }
    const index = this.hostLookupIndex;
    const charMap = this.characterByKey;
    const multiHost = this.hostItems.length > 1;
    const nowMs = this.timeAnchorMs;
    const out: ProjectedNeedsYouItem[] = [];
    for (let i = 0; i < list.length; i += 1) {
      const dec = list[i];
      const live = this.lookupAgentCard(index, dec.host_id, dec.agent_id);
      const asset = charMap.get(briefingWorkerKey(dec.host_id, dec.agent_id));
      const trimmedTitle = dec.agent_title.trim();
      const riskTrim = dec.risk_level !== null ? dec.risk_level.trim() : '';
      const isDanger = dec.kind === 'error' || isHighRiskLevel(dec.risk_level);
      const rec = dec.router_recommendation;
      const recReason = (rec !== null && rec.reason !== undefined && rec.reason !== null)
        ? rec.reason.trim()
        : '';
      out.push({
        key: `ny_${dec.key}`,
        decision: dec,
        title: trimmedTitle.length > 0 ? trimmedTitle : dec.agent_id,
        status: dec.kind === 'error' ? 'failed' : 'awaiting_permission',
        tone: isDanger ? 'danger' : 'warning',
        characterId: asset !== undefined ? asset.id : '',
        provider: live !== null ? live.provider : '',
        modelLabel: this.lookupModelLabel(index, dec.host_id, live),
        effortLabel: resolveAgentEffortDisplay(live),
        agentLabel: resolveAgentFallbackLabel(live),
        statusLabel: dec.kind === 'plan'
          ? $r('app.string.briefing_planReviewBadge')
          : (dec.kind === 'error'
            ? $r('app.string.briefing_errorBadge')
            : $r('app.string.overview_subagentApprovalRequired')),
        secondaryMeta: multiHost ? dec.host_name : '',
        elapsedText: formatBriefingElapsedResource(dec.updated_at_ms, nowMs),
        riskLevelTrimmed: riskTrim,
        riskBadgeLabel: resolveRiskBadgeResource(dec.risk_level),
        riskBadgeFg: resolveRiskBadgeTextColor(dec.risk_level),
        riskBadgeBg: resolveRiskBadgeBgColor(dec.risk_level),
        summaryText: dec.summary.trim(),
        hasRecommendation: rec !== null,
        recIsDeny: rec !== null && rec.decision === 'deny',
        recReasonText: recReason,
        hasPermissionActions: dec.kind === 'permission' && dec.request_id !== null && dec.request_id.length > 0,
        isPlan: dec.kind === 'plan'
      });
    }
    return out;
  }

  @Computed
  get projectedMissionWorkers(): ProjectedBriefingWorkerItem[] {
    return this.projectWorkerList(
      'prog_m',
      this.inProgressPage.visibleMissionWorkers,
      this.hostLookupIndex,
      this.characterByKey,
      this.hostItems.length > 1,
      this.timeAnchorMs
    );
  }

  @Computed
  get projectedOtherWorkers(): ProjectedBriefingWorkerItem[] {
    return this.projectWorkerList(
      'prog_o',
      this.inProgressPage.visibleOtherWorkers,
      this.hostLookupIndex,
      this.characterByKey,
      this.hostItems.length > 1,
      this.timeAnchorMs
    );
  }

  @Computed
  get projectedVisibleCompletedWorkers(): ProjectedBriefingWorkerItem[] {
    const all = this.partitionedWorkers.completedWorkers;
    const slice = this.showAllCompleted || all.length <= DEFAULT_VISIBLE_WORKERS
      ? all
      : all.slice(0, DEFAULT_VISIBLE_WORKERS);
    return this.projectWorkerList(
      'done',
      slice,
      this.hostLookupIndex,
      this.characterByKey,
      this.hostItems.length > 1,
      this.timeAnchorMs
    );
  }

  @Computed
  get projectedVisibleWaiting(): ProjectedWaitingItem[] {
    const all = this.waitingItems;
    const limit = this.showAllWaiting ? all.length : Math.min(all.length, DEFAULT_VISIBLE_WAITING);
    const nowMs = this.timeAnchorMs;
    const out: ProjectedWaitingItem[] = [];
    for (let i = 0; i < limit; i += 1) {
      const item = all[i];
      const hasCountdown = item.due_at_ms !== null && item.due_at_ms > 0;
      const symbol = item.kind === 'timer'
        ? $r('sys.symbol.alarm')
        : (item.kind === 'goal' ? $r('sys.symbol.dart_target') : $r('sys.symbol.clock'));
      const iconColor = item.kind === 'goal'
        ? ORBIT_COLOR.statusDirect
        : (item.kind === 'timer' ? ORBIT_COLOR.statusInfo : ORBIT_COLOR.fgMuted);
      out.push({
        key: `wait_${item.key}`,
        item: item,
        symbol: symbol,
        iconColor: iconColor,
        hasCountdown: hasCountdown,
        countdownText: hasCountdown && item.due_at_ms !== null
          ? formatWaitCountdownResource(item.due_at_ms, nowMs)
          : '',
        detailText: item.detail.trim()
      });
    }
    return out;
  }

  @Computed
  get projectedVisibleActivity(): ProjectedActivityItem[] {
    const all = this.filteredActivity;
    const limit = this.showAllActivity ? all.length : Math.min(all.length, DEFAULT_VISIBLE_ACTIVITY);
    const nowMs = this.timeAnchorMs;
    const out: ProjectedActivityItem[] = [];
    for (let i = 0; i < limit; i += 1) {
      const entry = all[i];
      const reasonText = entry.reason.trim();
      const entryKey = `${entry.seq}:${entry.timestamp_ms}`;
      out.push({
        key: `act_${entry.seq}_${entry.timestamp_ms}`,
        entryKey: entryKey,
        entry: entry,
        isDeny: entry.decision.trim().toLowerCase() === 'deny',
        elapsedText: formatBriefingElapsedResource(entry.timestamp_ms, nowMs),
        actorLabel: resolveActorLabelResource(entry.actor),
        reasonText: reasonText,
        expandable: reasonText.length > 0,
        hasAgentLink: entry.agent_id !== undefined && entry.agent_id !== null && entry.agent_id.length > 0
      });
    }
    return out;
  }

  @Computed
  get hasAnyWorkSection(): boolean {
    return (
      this.needsYouItems.length > 0 ||
      this.partitionedWorkers.inProgressCount > 0 ||
      this.waitingItems.length > 0 ||
      this.partitionedWorkers.completedWorkers.length > 0 ||
      this.filteredActivity.length > 0
    );
  }

  @Computed
  get flatBriefingRows(): BriefingFlatRow[] {
    const rows: BriefingFlatRow[] = [];
    const nextSectionGap = (): number => (rows.length === 0 ? 0 : OrbitTokens.SPACE_MD);

    if (!this.awayBannerDismissed && this.sinceLastVisit.hasSummary) {
      rows.push(makeFlatRow('away_banner', 'away_banner', 0));
    }

    if (this.projectedNeedsYou.length > 0) {
      rows.push(makeFlatRow('hdr_needs_you', 'hdr_needs_you', nextSectionGap()));
      if (!this.collapsedNeedsYou) {
        const list = this.projectedNeedsYou;
        for (let i = 0; i < list.length; i += 1) {
          rows.push(makeFlatRow(list[i].key, 'needs_you_card', OrbitTokens.SPACE_SM, list[i]));
        }
      }
    }

    if (this.partitionedWorkers.inProgressCount > 0) {
      rows.push(makeFlatRow('hdr_in_progress', 'hdr_in_progress', nextSectionGap()));
      if (!this.collapsedInProgress) {
        const missionList = this.projectedMissionWorkers;
        for (let i = 0; i < missionList.length; i += 1) {
          rows.push(
            makeFlatRow(
              missionList[i].rowKey,
              'worker_row',
              i === 0 ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_MICRO,
              null,
              missionList[i]
            )
          );
        }
        const otherList = this.projectedOtherWorkers;
        if (otherList.length > 0) {
          if (missionList.length > 0) {
            rows.push(makeFlatRow('lbl_other_active', 'other_active_label', OrbitTokens.SPACE_SM));
          }
          for (let i = 0; i < otherList.length; i += 1) {
            rows.push(
              makeFlatRow(
                otherList[i].rowKey,
                'worker_row',
                i === 0 && missionList.length === 0 ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_MICRO,
                null,
                otherList[i]
              )
            );
          }
        }
        if (this.inProgressPage.showToggle) {
          rows.push(
            makeFlatRow(
              'more_in_progress',
              'show_more',
              OrbitTokens.SPACE_XS,
              null,
              null,
              null,
              null,
              'in_progress',
              this.showAllInProgress,
              this.inProgressPage.hiddenCount
            )
          );
        }
      }
    }

    if (this.waitingItems.length > 0) {
      rows.push(makeFlatRow('hdr_waiting', 'hdr_waiting', nextSectionGap()));
      if (!this.collapsedWaiting) {
        const list = this.projectedVisibleWaiting;
        for (let i = 0; i < list.length; i += 1) {
          rows.push(makeFlatRow(list[i].key, 'waiting_row', OrbitTokens.SPACE_XS, null, null, list[i]));
        }
        if (this.waitingItems.length > DEFAULT_VISIBLE_WAITING) {
          rows.push(
            makeFlatRow(
              'more_waiting',
              'show_more',
              OrbitTokens.SPACE_XS,
              null,
              null,
              null,
              null,
              'waiting',
              this.showAllWaiting,
              this.waitingItems.length - DEFAULT_VISIBLE_WAITING
            )
          );
        }
      }
    }

    if (this.partitionedWorkers.completedWorkers.length > 0) {
      rows.push(makeFlatRow('hdr_completed', 'hdr_completed', nextSectionGap()));
      if (!this.collapsedCompleted) {
        const list = this.projectedVisibleCompletedWorkers;
        for (let i = 0; i < list.length; i += 1) {
          rows.push(
            makeFlatRow(
              list[i].rowKey,
              'worker_row',
              i === 0 ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_MICRO,
              null,
              list[i]
            )
          );
        }
        if (this.partitionedWorkers.completedWorkers.length > DEFAULT_VISIBLE_WORKERS) {
          rows.push(
            makeFlatRow(
              'more_completed',
              'show_more',
              OrbitTokens.SPACE_XS,
              null,
              null,
              null,
              null,
              'completed',
              this.showAllCompleted,
              this.partitionedWorkers.completedWorkers.length - DEFAULT_VISIBLE_WORKERS
            )
          );
        }
      }
    }

    if (this.filteredActivity.length > 0) {
      rows.push(makeFlatRow('hdr_handled', 'hdr_handled', nextSectionGap()));
      if (!this.collapsedHandled) {
        const list = this.projectedVisibleActivity;
        for (let i = 0; i < list.length; i += 1) {
          rows.push(
            makeFlatRow(
              list[i].key,
              'activity_row',
              OrbitTokens.SPACE_XS,
              null,
              null,
              null,
              list[i]
            )
          );
        }
        if (this.filteredActivity.length > DEFAULT_VISIBLE_ACTIVITY) {
          rows.push(
            makeFlatRow(
              'more_activity',
              'show_more',
              OrbitTokens.SPACE_XS,
              null,
              null,
              null,
              null,
              'activity',
              this.showAllActivity,
              this.filteredActivity.length - DEFAULT_VISIBLE_ACTIVITY
            )
          );
        }
      }
    }

    if (!this.hasAnyWorkSection && this.hostItems.length <= 1) {
      rows.push(makeFlatRow('all_quiet', 'all_quiet', nextSectionGap()));
    }

    if (this.hostItems.length > 1) {
      rows.push(makeFlatRow('hdr_hosts', 'hdr_hosts', nextSectionGap()));
      if (!this.collapsedHosts) {
        rows.push(makeFlatRow('hosts_wrap', 'hosts_wrap', OrbitTokens.SPACE_XS));
      }
    }

    return rows;
  }

  private resolveLiveAgentDirect(hostId: string, agentId: string): AgentCardDto | null {
    const detail = this.fleetStore.getCachedHostDetail(hostId);
    if (detail === null) {
      return null;
    }
    for (let i = 0; i < detail.agents.length; i += 1) {
      if (detail.agents[i].agent_id === agentId) {
        return detail.agents[i];
      }
    }
    return null;
  }

  private isActivityExpanded(key: string): boolean {
    return this.expandedActivityKeys.indexOf(key) >= 0;
  }

  private toggleActivityExpanded(key: string): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
      if (this.isActivityExpanded(key)) {
        this.expandedActivityKeys = this.expandedActivityKeys.filter((k: string): boolean => k !== key);
      } else {
        this.expandedActivityKeys = this.expandedActivityKeys.concat([key]);
      }
    });
    this.store.triggerHapticPreset('selection');
  }

  private toggleNeedsYouCollapsed(): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
      this.collapsedNeedsYou = !this.collapsedNeedsYou;
    });
    this.store.triggerHapticPreset('selection');
  }

  private toggleInProgressCollapsed(): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
      this.collapsedInProgress = !this.collapsedInProgress;
    });
    this.store.triggerHapticPreset('selection');
  }

  private toggleWaitingCollapsed(): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
      this.collapsedWaiting = !this.collapsedWaiting;
    });
    this.store.triggerHapticPreset('selection');
  }

  private toggleCompletedCollapsed(): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
      this.collapsedCompleted = !this.collapsedCompleted;
    });
    this.store.triggerHapticPreset('selection');
  }

  private toggleHandledCollapsed(): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
      this.collapsedHandled = !this.collapsedHandled;
    });
    this.store.triggerHapticPreset('selection');
  }

  private toggleHostsCollapsed(): void {
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
      this.collapsedHosts = !this.collapsedHosts;
    });
    this.store.triggerHapticPreset('selection');
  }

  private toggleShowAll(sectionId: string): void {
    this.store.triggerHapticPreset('selection');
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
      if (sectionId === 'in_progress') {
        this.showAllInProgress = !this.showAllInProgress;
      } else if (sectionId === 'waiting') {
        this.showAllWaiting = !this.showAllWaiting;
      } else if (sectionId === 'completed') {
        this.showAllCompleted = !this.showAllCompleted;
      } else if (sectionId === 'activity') {
        this.showAllActivity = !this.showAllActivity;
      }
    });
  }

  private handleRefresh(): void {
    const scope = `${this.fleetStore.selectedHostId}::${this.personalAgentStore.primaryRouterHostId}`;
    const pa = this.personalAgentRef;
    const activityHostId = pa !== null ? pa.hostId : this.personalAgentStore.primaryRouterHostId;
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(
          async (): Promise<void> => {
            this.store.refreshPersonalAgentBriefing(true);
            const tasks: Promise<void>[] = [this.store.pullRefreshFleetAsync()];
            if (activityHostId.length > 0) {
              tasks.push(
                this.store.refreshPersonalAgentActivity(activityHostId, 50, null, true)
                  .then((): void => {})
                  .catch((_err: Object): void => {})
              );
            }
            await Promise.all<void>(tasks);
            this.timeAnchorMs = Date.now();
          },
          160,
          10000
        );
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private confirmBatchApprove(): void {
    const frozenTargets: FrozenBatchApprovalTarget[] = snapshotBatchApprovalTargets(this.batchEligibleItems);
    const count = frozenTargets.length;
    if (count <= 0 || this.batchApproving) {
      return;
    }
    this.store.triggerHapticPreset('selection');
    this.getUIContext().showAlertDialog({
      title: $r('app.string.briefing_confirmBatchTitle', count),
      message: $r('app.string.briefing_confirmBatchMessage'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.common_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {
          // User canceled batch approval
        }
      },
      secondaryButton: {
        value: $r('app.string.common_confirm'),
        fontColor: ORBIT_COLOR.accentPrimary,
        action: (): void => {
          this.batchApproving = true;
          this.store.approveSafeBatchPermissions(frozenTargets).finally((): void => {
            this.batchApproving = false;
          });
        }
      }
    });
  }

  private openWorkerSession(
    hostId: string,
    agentId: string,
    eventKind: string = '',
    requestId: string = ''
  ): void {
    if (!this.embedded) {
      this.onClose();
    }
    this.store.openSessionFromDeepLink(hostId, agentId, eventKind, requestId, 0);
  }

  private async openDecisionDiffPreview(decision: BriefingDecisionDto): Promise<void> {
    this.store.triggerHapticPreset('selection');
    let liveAg = this.resolveLiveAgentDirect(decision.host_id, decision.agent_id);
    if (liveAg === null && decision.host_id.length > 0) {
      await this.fleetStore.reloadHostAsync(decision.host_id);
      liveAg = this.resolveLiveAgentDirect(decision.host_id, decision.agent_id);
    }
    const targetCwd = liveAg !== null ? liveAg.cwd : '';
    const trimmedCwdCheck = targetCwd.trim();
    if (trimmedCwdCheck.length === 0 || trimmedCwdCheck === '~') {
      this.store.showLocalizedToast(
        $r('app.string.briefing_diffTargetUnavailable'),
        'Workspace path unavailable for this request',
        true
      );
      return;
    }
    if (!this.embedded) {
      this.onClose();
    }
    this.store.openDecisionDiffForHostCwd(decision.host_id, targetCwd);
  }

  private handleArchiveDone(): void {
    const verified = selectConfirmedArchivableWorkers(
      this.partitionedWorkers.archivableCompletedWorkers,
      this.personalAgentStore.briefing,
      this.fleetStore.getAllCachedHostDetails()
    );
    if (verified.length === 0) {
      this.store.triggerHapticPreset('selection');
      return;
    }
    for (let i = 0; i < verified.length; i += 1) {
      const item = verified[i];
      this.store.archiveAgentOnHost(item.worker.host_id, item.worker.agent_id);
    }
    this.store.refreshPersonalAgentBriefing(true);
  }

  @Builder
  private renderAwayBanner() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      SymbolGlyph($r('sys.symbol.AI_person'))
        .fontSize(15)
        .minFontScale(1)
        .maxFontScale(1)
        .fontWeight(FontWeight.Normal)
        .fontColor([ORBIT_COLOR.iconPrimary])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .flexShrink(0)
        .accessibilityLevel('no')

      Text(
        this.sinceLastVisit.completed > 0 && this.sinceLastVisit.autoHandled > 0
          ? $r(
            'app.string.briefing_whileAwayBoth',
            this.sinceLastVisit.completed,
            this.sinceLastVisit.autoHandled
          )
          : (this.sinceLastVisit.completed > 0
            ? $r('app.string.briefing_whileAwayCompletedOnly', this.sinceLastVisit.completed)
            : $r('app.string.briefing_whileAwayHandledOnly', this.sinceLastVisit.autoHandled))
      )
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
        .fontFeature('"tnum" 1')
        .layoutWeight(1)

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(12)
          .minFontScale(1)
          .maxFontScale(1)
          .fontWeight(FontWeight.Medium)
          .fontColor([ORBIT_COLOR.fgMuted])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .accessibilityLevel('no')
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .padding(0)
      .responseRegion(HIT_ICON_36_REGION)
      .backgroundColor(Color.Transparent)
      .hoverEffect(HoverEffect.Highlight)
      .accessibilityText($r('app.string.common_close'))
      .flexShrink(0)
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        OrbitTheme.animateDisclosure(this.getUIContext(), this.store.shellStore.reducedMotion, (): void => {
          this.awayBannerDismissed = true;
        });
        const pa = this.personalAgentRef;
        if (pa !== null) {
          this.store.markPersonalAgentVisitedNow(pa.hostId, pa.agentId);
        }
      })
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_XS,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(OrbitTokens.RADIUS_MD)
    .attributeModifier(OrbitTheme.recessedWell(ORBIT_COLOR))
    .alignItems(VerticalAlign.Center)
    .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
  }

  @Builder
  private renderNeedsYouHeader() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Row()
          .width(OrbitTokens.DOT_SIZE)
          .height(OrbitTokens.DOT_SIZE)
          .borderRadius(3)
          .backgroundColor(ORBIT_COLOR.statusWarning)
          .flexShrink(0)

        Text($r('app.string.briefing_needsYouTitle'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)

        Text(`${this.needsYouItems.length}`)
          .attributeModifier(orbitTextMono(ORBIT_COLOR.statusWarning, FontWeight.Medium))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .flexShrink(0)
      }
      .layoutWeight(1)
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({
        left: OrbitTokens.SPACE_XS,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_SM)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed, true))
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityDescription(
        this.collapsedNeedsYou
          ? $r('app.string.briefing_expandSection')
          : $r('app.string.briefing_collapseSection')
      )
      .onClick((): void => {
        this.toggleNeedsYouCollapsed();
      })

      Row({ space: OrbitTokens.SPACE_MD }) {
        if (this.batchEligibleItems.length > 0) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Text($r('app.string.briefing_approveAll', this.batchEligibleItems.length))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.onAccent, FontWeight.Medium))
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .responseRegion(HIT_PILL_32_REGION)
          .hoverEffect(HoverEffect.Highlight)
          .enabled(!this.batchApproving)
          .opacity(this.batchApproving ? 0.55 : 1)
          .onClick((): void => {
            this.confirmBatchApprove();
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitDisclosureChevron({
            expanded: !this.collapsedNeedsYou,
            iconSize: 12,
            slotSize: 16,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
        .width(OrbitTokens.CONTROL_SM)
        .height(OrbitTokens.CONTROL_SM)
        .padding(0)
        .responseRegion(HIT_ICON_36_REGION)
        .backgroundColor(Color.Transparent)
        .hoverEffect(HoverEffect.Highlight)
        .accessibilityText(
          this.collapsedNeedsYou
            ? $r('app.string.briefing_expandSection')
            : $r('app.string.briefing_collapseSection')
        )
        .onClick((): void => {
          this.toggleNeedsYouCollapsed();
        })
      }
      .flexShrink(0)
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderInProgressHeader() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      if (this.collapsedInProgress) {
        OrbitSpinner({
          spinnerSize: 12,
          tone: 'secondary'
        })
      }

      Text($r('app.string.briefing_inProgressTitle'))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(1)

      Text(`${this.partitionedWorkers.inProgressCount}`)
        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgFaint))
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)

      Blank()

      Stack({ alignContent: Alignment.Center }) {
        OrbitDisclosureChevron({
          expanded: !this.collapsedInProgress,
          iconSize: 12,
          slotSize: 16,
          iconColor: ORBIT_COLOR.fgMuted
        })
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .flexShrink(0)
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_XS,
      right: 0,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(OrbitTokens.RADIUS_SM)
    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed, true))
    .hoverEffect(HoverEffect.Highlight)
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityDescription(
      this.collapsedInProgress
        ? $r('app.string.briefing_expandSection')
        : $r('app.string.briefing_collapseSection')
    )
    .onClick((): void => {
      this.toggleInProgressCollapsed();
    })
  }

  @Builder
  private renderWaitingHeader() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      SymbolGlyph($r('sys.symbol.alarm'))
        .fontSize(13)
        .minFontScale(1)
        .maxFontScale(1)
        .fontWeight(FontWeight.Normal)
        .fontColor([ORBIT_COLOR.statusInfo])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .flexShrink(0)
        .accessibilityLevel('no')

      Text($r('app.string.briefing_waitingTitle'))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(1)

      Text(`${this.waitingItems.length}`)
        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgFaint))
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)

      Blank()

      Stack({ alignContent: Alignment.Center }) {
        OrbitDisclosureChevron({
          expanded: !this.collapsedWaiting,
          iconSize: 12,
          slotSize: 16,
          iconColor: ORBIT_COLOR.fgMuted
        })
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .flexShrink(0)
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_XS,
      right: 0,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(OrbitTokens.RADIUS_SM)
    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed, true))
    .hoverEffect(HoverEffect.Highlight)
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityDescription(
      this.collapsedWaiting
        ? $r('app.string.briefing_expandSection')
        : $r('app.string.briefing_collapseSection')
    )
    .onClick((): void => {
      this.toggleWaitingCollapsed();
    })
  }

  @Builder
  private renderCompletedHeader() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Text($r('app.string.briefing_completedTitle'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)

        Text(`${this.partitionedWorkers.completedWorkers.length}`)
          .attributeModifier(orbitTextMono(ORBIT_COLOR.fgFaint))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .flexShrink(0)
      }
      .layoutWeight(1)
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({
        left: OrbitTokens.SPACE_XS,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_SM)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed, true))
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityDescription(
        this.collapsedCompleted
          ? $r('app.string.briefing_expandSection')
          : $r('app.string.briefing_collapseSection')
      )
      .onClick((): void => {
        this.toggleCompletedCollapsed();
      })

      Row({ space: OrbitTokens.SPACE_MD }) {
        if (this.partitionedWorkers.archivableCompletedWorkers.length > 0) {
          Button($r('app.string.overview_archiveDone'), { type: ButtonType.Normal, stateEffect: true })
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgSecondary, Color.Transparent))
            .borderRadius(OrbitTokens.RADIUS_SM)
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .responseRegion(HIT_PILL_32_REGION)
            .hoverEffect(HoverEffect.Highlight)
            .onClick((): void => {
              this.handleArchiveDone();
            })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitDisclosureChevron({
            expanded: !this.collapsedCompleted,
            iconSize: 12,
            slotSize: 16,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
        .width(OrbitTokens.CONTROL_SM)
        .height(OrbitTokens.CONTROL_SM)
        .padding(0)
        .responseRegion(HIT_ICON_36_REGION)
        .backgroundColor(Color.Transparent)
        .hoverEffect(HoverEffect.Highlight)
        .accessibilityText(
          this.collapsedCompleted
            ? $r('app.string.briefing_expandSection')
            : $r('app.string.briefing_collapseSection')
        )
        .onClick((): void => {
          this.toggleCompletedCollapsed();
        })
      }
      .flexShrink(0)
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderHandledHeader() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Text($r('app.string.briefing_handledForYouTitle'))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(1)

      Text(`${this.filteredActivity.length}`)
        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgFaint))
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)

      Blank()

      Stack({ alignContent: Alignment.Center }) {
        OrbitDisclosureChevron({
          expanded: !this.collapsedHandled,
          iconSize: 12,
          slotSize: 16,
          iconColor: ORBIT_COLOR.fgMuted
        })
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .flexShrink(0)
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_XS,
      right: 0,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(OrbitTokens.RADIUS_SM)
    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed, true))
    .hoverEffect(HoverEffect.Highlight)
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityDescription(
      this.collapsedHandled
        ? $r('app.string.briefing_expandSection')
        : $r('app.string.briefing_collapseSection')
    )
    .onClick((): void => {
      this.toggleHandledCollapsed();
    })
  }

  @Builder
  private renderHostsHeader() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Text($r('app.string.briefing_hostsTitle'))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(1)

      Blank()

      Text(
        $r(
          'app.string.briefing_hostsOnlineSummary',
          this.briefingData?.counts.hosts_online ?? 0,
          this.briefingData?.counts.hosts_total ?? this.hostItems.length
        )
      )
        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)

      Stack({ alignContent: Alignment.Center }) {
        OrbitDisclosureChevron({
          expanded: !this.collapsedHosts,
          iconSize: 12,
          slotSize: 16,
          iconColor: ORBIT_COLOR.fgMuted
        })
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .flexShrink(0)
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_XS,
      right: 0,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(OrbitTokens.RADIUS_SM)
    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed, true))
    .hoverEffect(HoverEffect.Highlight)
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityDescription(
      this.collapsedHosts
        ? $r('app.string.briefing_expandSection')
        : $r('app.string.briefing_collapseSection')
    )
    .onClick((): void => {
      this.toggleHostsCollapsed();
    })
  }

  @Builder
  private renderHostsWrap() {
    Flex({
      wrap: FlexWrap.Wrap,
      space: {
        main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
        cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
      }
    }) {
      ForEach(
        this.hostItems,
        (host: BriefingHostDto): void => {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Row()
              .width(OrbitTokens.DOT_SIZE)
              .height(OrbitTokens.DOT_SIZE)
              .borderRadius(3)
              .backgroundColor(
                host.online ? ORBIT_COLOR.statusDirect : ORBIT_COLOR.fgMuted
              )
              .flexShrink(0)

            Text(host.name)
              .attributeModifier(
                orbitTextMeta(
                  host.is_personal_agent_host
                    ? ORBIT_COLOR.fgPrimary
                    : ORBIT_COLOR.fgSecondary,
                  host.is_personal_agent_host ? FontWeight.Medium : FontWeight.Normal
                )
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .ellipsisMode(EllipsisMode.CENTER)
              .constraintSize({ maxWidth: 120 })

            if (host.is_personal_agent_host) {
              SymbolGlyph($r('sys.symbol.AI_person'))
                .fontSize(12)
                .minFontScale(1)
                .maxFontScale(1)
                .fontWeight(FontWeight.Normal)
                .fontColor([ORBIT_COLOR.iconPrimary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .flexShrink(0)
                .accessibilityLevel('no')
            }
          }
          .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .responseRegion(HIT_PILL_36_REGION)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .attributeModifier(
            orbitInteractiveRowBg(
              host.is_personal_agent_host ? ORBIT_COLOR.subtleSurface : ORBIT_COLOR.recessed,
              ORBIT_COLOR.headerBtnPressed,
              true
            )
          )
          .border({
            width: OrbitTokens.HAIRLINE,
            color: host.is_personal_agent_host ? ORBIT_COLOR.borderDefault : ORBIT_COLOR.hairline
          })
          .hoverEffect(HoverEffect.Highlight)
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .onClick((): void => {
            this.store.triggerHapticPreset('selection');
            if (!this.embedded) {
              this.onClose();
            }
            this.store.selectHost(host.host_id);
          })
        },
        (host: BriefingHostDto): string => `bhost_${host.host_id}`
      )
    }
    .width('100%')
  }

  private openWaitingItem(row: ProjectedWaitingItem): void {
    this.store.triggerHapticPreset('selection');
    const pa = this.personalAgentRef;
    if (pa !== null && row.item.host_id === pa.hostId && row.item.agent_id === pa.agentId) {
      if (!this.embedded) {
        this.onClose();
      }
      this.store.openAutomationsSheet();
    } else {
      this.openWorkerSession(row.item.host_id, row.item.agent_id);
    }
  }

  private openActivitySession(entry: PersonalAgentActivityEntryDto): void {
    this.store.triggerHapticPreset('selection');
    const targetHost = (entry.host_id !== undefined && entry.host_id !== null && entry.host_id.length > 0)
      ? entry.host_id
      : (this.personalAgentRef?.hostId ?? this.fleetStore.selectedHostId);
    if (entry.agent_id !== undefined && entry.agent_id !== null) {
      this.openWorkerSession(targetHost, entry.agent_id);
    }
  }

  build() {
    Column({ space: 0 }) {
      // Header bar: canonical OrbitSheetHeader in modal sheet mode, compact flat rail header when embedded.
      if (!this.embedded) {
        OrbitSheetHeader({
          title: $r('app.string.briefing_title'),
          onClose: (): void => {
            this.onClose();
          }
        }) {
          if (this.isRefreshing) {
            Stack({ alignContent: Alignment.Center }) {
              OrbitSpinner({
                spinnerSize: 16,
                tone: 'secondary'
              })
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
            .borderRadius(OrbitTokens.HIT_COMPACT / 2)
            .backgroundColor(ORBIT_COLOR.subtleSurface)
            .enabled(false)
            .accessibilityText($r('app.string.action_refresh'))
          } else {
            OrbitHeaderIconButton({
              symbol: $r('sys.symbol.arrow_clockwise'),
              iconSize: 18,
              iconColor: ORBIT_COLOR.iconSecondary,
              accessibilityLabel: $r('app.string.action_refresh'),
              buttonSize: OrbitTokens.HIT_COMPACT,
              showFallbackBorder: false,
              triggerHaptic: false,
              onAction: (): void => {
                this.handleRefresh();
              }
            })
          }

          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.slider_horizontal_2'),
            iconSize: 18,
            iconColor: ORBIT_COLOR.iconSecondary,
            accessibilityLabel: $r('app.string.briefing_openSettings'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            showFallbackBorder: false,
            onAction: (): void => {
              this.onClose();
              this.store.openRouterMeshSheet();
            }
          })
        }
      } else {
        Row({ space: OrbitTokens.SPACE_XS }) {
          SymbolGlyph($r('sys.symbol.AI_person'))
            .fontSize(16)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.iconPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
            .accessibilityLevel('no')

          Text($r('app.string.briefing_title'))
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
            .layoutWeight(1)

          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.slider_horizontal_2'),
            iconSize: 17,
            iconColor: ORBIT_COLOR.iconSecondary,
            accessibilityLabel: $r('app.string.briefing_openSettings'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            useImmersiveMaterial: false,
            showFallbackBorder: false,
            onAction: (): void => {
              this.store.openRouterMeshSheet();
            }
          })
            .flexShrink(0)

          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.xmark'),
            iconSize: 16,
            iconColor: ORBIT_COLOR.iconPrimary,
            accessibilityLabel: $r('app.string.briefing_hideBriefing'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            useImmersiveMaterial: false,
            showFallbackBorder: false,
            onAction: (): void => {
              this.onClose();
            }
          })
            .flexShrink(0)
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .alignItems(VerticalAlign.Center)

        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(ORBIT_COLOR.hairline)
          .width('100%')
      }

      // Six-section virtualized briefing body: only use pull-to-refresh when embedded so bottom-sheet drag doesn't conflict.
      if (this.embedded) {
        Refresh({ refreshing: $$this.isRefreshing }) {
          List({ space: 0 }) {
            Repeat<BriefingFlatRow>(this.flatBriefingRows)
              .key((row: BriefingFlatRow): string => row.key)
              .templateId((row: BriefingFlatRow): string => resolveBriefingTemplateId(row))
              .template('needs_you_card', (ri: RepeatItem<BriefingFlatRow>) => {
                ListItem() {
                  if (ri.item.needsYou !== null) {
                    BriefingNeedsYouCardView({
                      item: ri.item.needsYou,
                      onOpenSession: (): void => {
                        const ny = ri.item.needsYou;
                        if (ny !== null) {
                          this.openWorkerSession(
                            ny.decision.host_id,
                            ny.decision.agent_id,
                            ny.decision.kind === 'permission' ? 'permission_required' : '',
                            ny.decision.request_id ?? ''
                          );
                        }
                      },
                      onOpenDiff: (): void => {
                        const ny = ri.item.needsYou;
                        if (ny !== null) {
                          this.openDecisionDiffPreview(ny.decision);
                        }
                      },
                      onResolveDecision: (decision: string): void => {
                        const ny = ri.item.needsYou;
                        if (ny !== null) {
                          this.store.resolveBriefingDecision(ny.decision, decision);
                        }
                      },
                      onOpenAction: (): void => {
                        const ny = ri.item.needsYou;
                        if (ny !== null) {
                          this.store.triggerHapticPreset('selection');
                          this.openWorkerSession(
                            ny.decision.host_id,
                            ny.decision.agent_id,
                            ny.decision.kind === 'permission' ? 'permission_required' : '',
                            ny.decision.request_id ?? ''
                          );
                        }
                      }
                    })
                  }
                }
                .padding({
                  left: this.bodyHorizontalPad,
                  right: this.bodyHorizontalPad,
                  top: ri.item.topGapVp,
                  bottom: 0
                })
              })
              .template('worker_row', (ri: RepeatItem<BriefingFlatRow>) => {
                ListItem() {
                  if (ri.item.worker !== null) {
                    OrbitAgentListItem({
                      variant: 'row',
                      title: ri.item.worker.title,
                      status: ri.item.worker.status,
                      characterId: ri.item.worker.characterId,
                      avatarSeedKey: ri.item.worker.agentId,
                      provider: ri.item.worker.provider,
                      modelLabel: ri.item.worker.modelLabel,
                      effortLabel: ri.item.worker.effortLabel,
                      agentLabel: ri.item.worker.agentLabel,
                      secondaryMeta: ri.item.worker.secondaryMeta,
                      titleTrailingText: ri.item.worker.elapsedText,
                      indentLevel: ri.item.worker.indentLevel,
                      depth: ri.item.worker.depth,
                      triggerHaptic: true,
                      onItemClick: (): void => {
                        const w = ri.item.worker;
                        if (w !== null) {
                          this.openWorkerSession(w.hostId, w.agentId);
                        }
                      }
                    })
                  }
                }
                .padding({
                  left: this.bodyHorizontalPad,
                  right: this.bodyHorizontalPad,
                  top: ri.item.topGapVp,
                  bottom: 0
                })
              })
              .template('waiting_row', (ri: RepeatItem<BriefingFlatRow>) => {
                ListItem() {
                  if (ri.item.waiting !== null) {
                    BriefingWaitingRowView({
                      row: ri.item.waiting,
                      onSelect: (): void => {
                        const wt = ri.item.waiting;
                        if (wt !== null) {
                          this.openWaitingItem(wt);
                        }
                      }
                    })
                  }
                }
                .padding({
                  left: this.bodyHorizontalPad,
                  right: this.bodyHorizontalPad,
                  top: ri.item.topGapVp,
                  bottom: 0
                })
              })
              .template('activity_row', (ri: RepeatItem<BriefingFlatRow>) => {
                ListItem() {
                  if (ri.item.activity !== null) {
                    BriefingActivityRowView({
                      row: ri.item.activity,
                      isExpanded: this.isActivityExpanded(ri.item.activity.entryKey),
                      reducedMotion: this.store.shellStore.reducedMotion,
                      onToggleExpand: (): void => {
                        const act = ri.item.activity;
                        if (act !== null) {
                          this.toggleActivityExpanded(act.entryKey);
                        }
                      },
                      onOpenSession: (): void => {
                        const act = ri.item.activity;
                        if (act !== null) {
                          this.openActivitySession(act.entry);
                        }
                      }
                    })
                  }
                }
                .padding({
                  left: this.bodyHorizontalPad,
                  right: this.bodyHorizontalPad,
                  top: ri.item.topGapVp,
                  bottom: 0
                })
              })
              .template('show_more', (ri: RepeatItem<BriefingFlatRow>) => {
                ListItem() {
                  Row() {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Text(
                        ri.item.expanded
                          ? $r('app.string.common_showLess')
                          : $r('app.string.common_showMore', ri.item.hiddenCount)
                      )
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                        .fontFeature('"tnum" 1')
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .backgroundColor(Color.Transparent)
                    .borderRadius(OrbitTokens.RADIUS_SM)
                    .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
                    .padding({
                      left: OrbitTokens.SPACE_SM,
                      right: OrbitTokens.SPACE_SM,
                      top: OrbitTokens.SPACE_XS,
                      bottom: OrbitTokens.SPACE_XS
                    })
                    .responseRegion(HIT_PILL_36_REGION)
                    .hoverEffect(HoverEffect.Highlight)
                    .onClick((): void => {
                      this.toggleShowAll(ri.item.sectionId);
                    })
                  }
                  .width('100%')
                  .justifyContent(FlexAlign.Start)
                }
                .padding({
                  left: this.bodyHorizontalPad,
                  right: this.bodyHorizontalPad,
                  top: ri.item.topGapVp,
                  bottom: 0
                })
              })
              .each((ri: RepeatItem<BriefingFlatRow>) => {
                ListItem() {
                  if (ri.item.kind === 'away_banner') {
                    this.renderAwayBanner()
                  } else if (ri.item.kind === 'hdr_needs_you') {
                    this.renderNeedsYouHeader()
                  } else if (ri.item.kind === 'hdr_in_progress') {
                    this.renderInProgressHeader()
                  } else if (ri.item.kind === 'other_active_label') {
                    Text($r('app.string.briefing_otherActiveLabel'))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint, FontWeight.Medium))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .padding({ left: OrbitTokens.SPACE_SM, top: 0, bottom: OrbitTokens.SPACE_XS })
                      .width('100%')
                  } else if (ri.item.kind === 'hdr_waiting') {
                    this.renderWaitingHeader()
                  } else if (ri.item.kind === 'hdr_completed') {
                    this.renderCompletedHeader()
                  } else if (ri.item.kind === 'hdr_handled') {
                    this.renderHandledHeader()
                  } else if (ri.item.kind === 'all_quiet') {
                    Text($r('app.string.briefing_allQuiet'))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                      .width('100%')
                      .textAlign(TextAlign.Center)
                      .padding({ top: OrbitTokens.SPACE_XL, bottom: OrbitTokens.SPACE_XL })
                  } else if (ri.item.kind === 'hdr_hosts') {
                    this.renderHostsHeader()
                  } else if (ri.item.kind === 'hosts_wrap') {
                    this.renderHostsWrap()
                  }
                }
                .padding({
                  left: this.bodyHorizontalPad,
                  right: this.bodyHorizontalPad,
                  top: ri.item.topGapVp,
                  bottom: 0
                })
              })
              .virtualScroll({ totalCount: this.flatBriefingRows.length })
          }
          .width('100%')
          .height('100%')
          .cachedCount(8)
          .contentStartOffset(OrbitTokens.SPACE_MD)
          .contentEndOffset(OrbitTokens.SPACE_XL)
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
        .pullToRefresh(true)
        .onRefreshing((): void => {
          this.handleRefresh();
        })
        .width('100%')
        .layoutWeight(1)
      } else {
        List({ space: 0 }) {
          Repeat<BriefingFlatRow>(this.flatBriefingRows)
            .key((row: BriefingFlatRow): string => row.key)
            .templateId((row: BriefingFlatRow): string => resolveBriefingTemplateId(row))
            .template('needs_you_card', (ri: RepeatItem<BriefingFlatRow>) => {
              ListItem() {
                if (ri.item.needsYou !== null) {
                  BriefingNeedsYouCardView({
                    item: ri.item.needsYou,
                    onOpenSession: (): void => {
                      const ny = ri.item.needsYou;
                      if (ny !== null) {
                        this.openWorkerSession(
                          ny.decision.host_id,
                          ny.decision.agent_id,
                          ny.decision.kind === 'permission' ? 'permission_required' : '',
                          ny.decision.request_id ?? ''
                        );
                      }
                    },
                    onOpenDiff: (): void => {
                      const ny = ri.item.needsYou;
                      if (ny !== null) {
                        this.openDecisionDiffPreview(ny.decision);
                      }
                    },
                    onResolveDecision: (decision: string): void => {
                      const ny = ri.item.needsYou;
                      if (ny !== null) {
                        this.store.resolveBriefingDecision(ny.decision, decision);
                      }
                    },
                    onOpenAction: (): void => {
                      const ny = ri.item.needsYou;
                      if (ny !== null) {
                        this.store.triggerHapticPreset('selection');
                        this.openWorkerSession(
                          ny.decision.host_id,
                          ny.decision.agent_id,
                          ny.decision.kind === 'permission' ? 'permission_required' : '',
                          ny.decision.request_id ?? ''
                        );
                      }
                    }
                  })
                }
              }
              .padding({
                left: this.bodyHorizontalPad,
                right: this.bodyHorizontalPad,
                top: ri.item.topGapVp,
                bottom: 0
              })
            })
            .template('worker_row', (ri: RepeatItem<BriefingFlatRow>) => {
              ListItem() {
                if (ri.item.worker !== null) {
                  OrbitAgentListItem({
                    variant: 'row',
                    title: ri.item.worker.title,
                    status: ri.item.worker.status,
                    characterId: ri.item.worker.characterId,
                    avatarSeedKey: ri.item.worker.agentId,
                    provider: ri.item.worker.provider,
                    modelLabel: ri.item.worker.modelLabel,
                    effortLabel: ri.item.worker.effortLabel,
                    agentLabel: ri.item.worker.agentLabel,
                    secondaryMeta: ri.item.worker.secondaryMeta,
                    titleTrailingText: ri.item.worker.elapsedText,
                    indentLevel: ri.item.worker.indentLevel,
                    depth: ri.item.worker.depth,
                    triggerHaptic: true,
                    onItemClick: (): void => {
                      const w = ri.item.worker;
                      if (w !== null) {
                        this.openWorkerSession(w.hostId, w.agentId);
                      }
                    }
                  })
                }
              }
              .padding({
                left: this.bodyHorizontalPad,
                right: this.bodyHorizontalPad,
                top: ri.item.topGapVp,
                bottom: 0
              })
            })
            .template('waiting_row', (ri: RepeatItem<BriefingFlatRow>) => {
              ListItem() {
                if (ri.item.waiting !== null) {
                  BriefingWaitingRowView({
                    row: ri.item.waiting,
                    onSelect: (): void => {
                      const wt = ri.item.waiting;
                      if (wt !== null) {
                        this.openWaitingItem(wt);
                      }
                    }
                  })
                }
              }
              .padding({
                left: this.bodyHorizontalPad,
                right: this.bodyHorizontalPad,
                top: ri.item.topGapVp,
                bottom: 0
              })
            })
            .template('activity_row', (ri: RepeatItem<BriefingFlatRow>) => {
              ListItem() {
                if (ri.item.activity !== null) {
                  BriefingActivityRowView({
                    row: ri.item.activity,
                    isExpanded: this.isActivityExpanded(ri.item.activity.entryKey),
                    reducedMotion: this.store.shellStore.reducedMotion,
                    onToggleExpand: (): void => {
                      const act = ri.item.activity;
                      if (act !== null) {
                        this.toggleActivityExpanded(act.entryKey);
                      }
                    },
                    onOpenSession: (): void => {
                      const act = ri.item.activity;
                      if (act !== null) {
                        this.openActivitySession(act.entry);
                      }
                    }
                  })
                }
              }
              .padding({
                left: this.bodyHorizontalPad,
                right: this.bodyHorizontalPad,
                top: ri.item.topGapVp,
                bottom: 0
              })
            })
            .template('show_more', (ri: RepeatItem<BriefingFlatRow>) => {
              ListItem() {
                Row() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Text(
                      ri.item.expanded
                        ? $r('app.string.common_showLess')
                        : $r('app.string.common_showMore', ri.item.hiddenCount)
                    )
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                      .fontFeature('"tnum" 1')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .backgroundColor(Color.Transparent)
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
                  .padding({
                    left: OrbitTokens.SPACE_SM,
                    right: OrbitTokens.SPACE_SM,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .responseRegion(HIT_PILL_36_REGION)
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick((): void => {
                    this.toggleShowAll(ri.item.sectionId);
                  })
                }
                .width('100%')
                .justifyContent(FlexAlign.Start)
              }
              .padding({
                left: this.bodyHorizontalPad,
                right: this.bodyHorizontalPad,
                top: ri.item.topGapVp,
                bottom: 0
              })
            })
            .each((ri: RepeatItem<BriefingFlatRow>) => {
              ListItem() {
                if (ri.item.kind === 'away_banner') {
                  this.renderAwayBanner()
                } else if (ri.item.kind === 'hdr_needs_you') {
                  this.renderNeedsYouHeader()
                } else if (ri.item.kind === 'hdr_in_progress') {
                  this.renderInProgressHeader()
                } else if (ri.item.kind === 'other_active_label') {
                  Text($r('app.string.briefing_otherActiveLabel'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .padding({ left: OrbitTokens.SPACE_SM, top: 0, bottom: OrbitTokens.SPACE_XS })
                    .width('100%')
                } else if (ri.item.kind === 'hdr_waiting') {
                  this.renderWaitingHeader()
                } else if (ri.item.kind === 'hdr_completed') {
                  this.renderCompletedHeader()
                } else if (ri.item.kind === 'hdr_handled') {
                  this.renderHandledHeader()
                } else if (ri.item.kind === 'all_quiet') {
                  Text($r('app.string.briefing_allQuiet'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                    .width('100%')
                    .textAlign(TextAlign.Center)
                    .padding({ top: OrbitTokens.SPACE_XL, bottom: OrbitTokens.SPACE_XL })
                } else if (ri.item.kind === 'hdr_hosts') {
                  this.renderHostsHeader()
                } else if (ri.item.kind === 'hosts_wrap') {
                  this.renderHostsWrap()
                }
              }
              .padding({
                left: this.bodyHorizontalPad,
                right: this.bodyHorizontalPad,
                top: ri.item.topGapVp,
                bottom: 0
              })
            })
            .virtualScroll({ totalCount: this.flatBriefingRows.length })
        }
        .width('100%')
        .layoutWeight(1)
        .cachedCount(8)
        .contentStartOffset(OrbitTokens.SPACE_MD)
        .contentEndOffset(Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp))
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
    .accessibilityText($r('app.string.briefing_ariaLabel'))
  }
}
