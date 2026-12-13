import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import {
  AgentCardDto,
  BriefingDecisionDto,
  BriefingWorkerDto,
  PersonalAgentBriefingDto,
  ProviderSubagentDescriptorDto,
  SessionSubagentEntryDto,
  StageTurnDto,
  formatProviderLabel,
  nonBlankPath,
  resolveSubagentActualHostId,
  resolveSubagentDirectParentAgentId,
  resolveSubagentDirectParentHostId
} from '../../model/OrbitTypes';
import {
  isAgentCardArchived,
  mapAgentCardToListStatus,
  mapManagedSubagentCardStatus,
  mapProviderSubagentStatus,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveAgentListStatusResource,
  resolveCompactAgentModelLabel,
  resolveCrewSubagentRowStatus
} from '../../model/OrbitAgentDisplayModel';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  OrbitSidePanelTab,
  encodeSidePanelKeyTuple
} from '../../model/stores/OrbitSidePanelStore';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitInputModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitInputSubhead,
  orbitInteractiveRowBg,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitHeaderIconButton,
  OrbitIcon,
  OrbitSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard
} from '../common/OrbitCommonControls';
import { OrbitSubagentAvatar } from '../common/OrbitSubagentAvatar';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import { PlanReviewCard } from '../stage/PlanReviewCard';
import {
  ActiveTurnAgentStatusInput,
  hasStreamingAssistantMessage,
  resolveActiveTurnKeyFromState
} from '../stage/StageFoldLogic';
import { StageDelegatedDirectiveCard } from '../stage/StageAgentMessageCard';
import { StickyDecisionDock } from '../stage/StickyDecisionDock';

import {
  ScopedBriefingListItem,
  resolveFriendlyHostLabel
} from './OrbitScopedAgentTabHelpers';

@ComponentV2
export struct OrbitScopedBriefingTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private scopedBriefing: PersonalAgentBriefingDto | null = null;
  @Local private boundHostId: string = '';
  @Local private boundAgentId: string = '';
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  private loadSeq: number = 0;
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  private tabMounted: boolean = false;

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `scoped_briefing:${this.scopeKey}`,
        focusCooldownMs: 12_000,
        pollIntervalMs: 30_000,
        maxPollTicks: 8,
        shouldSkip: (): boolean => !this.tabMounted,
        onRevalidate: async (): Promise<void> => {
          const host = this.tab.hostId.trim();
          if (host.length > 0) {
            await this.fleetStore.reloadHostAsync(host).catch((_err: Object): void => {});
          }
          this.refreshScopedBriefing();
        }
      });
    }
    return this.autoRevalidate;
  }

  aboutToAppear(): void {
    this.tabMounted = true;
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.tabMounted = false;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
  }

  @Computed
  get boundHostDetailRevision(): number {
    const _rev = this.fleetStore.hostDetailRevision;
    const host = this.tab.hostId.trim();
    if (_rev < 0 || host.length === 0) {
      return 0;
    }
    return this.fleetStore.getHostDetailRevision(host);
  }

  @Monitor('tab', 'scopeKey', 'fleetStore.fleetRevision', 'boundHostDetailRevision')
  onBriefingDependencyChanged(_mon: IMonitor): void {
    this.refreshScopedBriefing();
  }

  private refreshScopedBriefing(): void {
    this.loadSeq += 1;
    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    this.boundHostId = host;
    this.boundAgentId = agent;
    if (host.length === 0) {
      this.scopedBriefing = null;
      return;
    }
    this.scopedBriefing = this.store.getScopedBriefing(host, agent.length > 0 ? agent : null);
  }

  @Computed
  get scopedDecisions(): BriefingDecisionDto[] {
    if (this.scopedBriefing === null || this.boundHostId.length === 0) {
      return [];
    }
    const out: BriefingDecisionDto[] = [];
    const list = this.scopedBriefing.needs_you;
    for (let i = 0; i < list.length; i++) {
      if (
        list[i].host_id === this.boundHostId &&
        (this.boundAgentId.length === 0 || list[i].agent_id === this.boundAgentId)
      ) {
        out.push(list[i]);
      }
    }
    return out;
  }

  @Computed
  get scopedWorkers(): BriefingWorkerDto[] {
    if (this.scopedBriefing === null || this.boundHostId.length === 0) {
      return [];
    }
    const seen: Set<string> = new Set<string>();
    const out: BriefingWorkerDto[] = [];
    const addWorker = (w: BriefingWorkerDto): void => {
      if (w.host_id !== this.boundHostId) {
        return;
      }
      if (this.boundAgentId.length > 0 && w.agent_id !== this.boundAgentId) {
        return;
      }
      const key = `${w.host_id}::${w.agent_id}`;
      if (seen.has(key)) {
        return;
      }
      seen.add(key);
      out.push(w);
    };
    const missions = this.scopedBriefing.missions ?? [];
    for (let i = 0; i < missions.length; i++) {
      addWorker(missions[i].root);
      const workers = missions[i].workers ?? [];
      for (let j = 0; j < workers.length; j++) {
        addWorker(workers[j]);
      }
    }
    const others = this.scopedBriefing.other_active ?? [];
    for (let i = 0; i < others.length; i++) {
      addWorker(others[i]);
    }
    return out;
  }

  @Computed
  get briefingListItems(): ScopedBriefingListItem[] {
    const out: ScopedBriefingListItem[] = [];
    const decisions = this.scopedDecisions;
    for (let i = 0; i < decisions.length; i += 1) {
      const dec = decisions[i];
      out.push({
        key: `sb_dec_${this.boundHostId}_${dec.key}`,
        kind: 'decision',
        decision: dec,
        worker: null,
        workersCount: 0,
        isFirstSection: false
      });
    }
    const workers = this.scopedWorkers;
    if (workers.length > 0) {
      out.push({
        key: `sb_hdr_workers_${this.boundHostId}`,
        kind: 'workers_header',
        decision: null,
        worker: null,
        workersCount: workers.length,
        isFirstSection: decisions.length === 0
      });
      for (let i = 0; i < workers.length; i += 1) {
        const w = workers[i];
        out.push({
          key: `sb_wrk_${w.host_id}_${w.agent_id}`,
          kind: 'worker',
          decision: null,
          worker: w,
          workersCount: 0,
          isFirstSection: false
        });
      }
    }
    return out;
  }

  @Computed
  get hostHeaderLabel(): string {
    if (this.scopedBriefing !== null && this.scopedBriefing.hosts.length > 0) {
      const name = this.scopedBriefing.hosts[0].name.trim();
      if (name.length > 0) {
        return name;
      }
    }
    return resolveFriendlyHostLabel(this.store, this.boundHostId);
  }

  private renderWorkerDotColor(state: string): ResourceColor {
    if (state === 'running') {
      return ORBIT_COLOR.accentPrimary;
    }
    if (state === 'awaiting') {
      return ORBIT_COLOR.statusWarning;
    }
    if (state === 'error') {
      return ORBIT_COLOR.statusDanger;
    }
    return ORBIT_COLOR.statusDirect;
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (!this.compactSheetMode) {
            Text($r('app.string.briefing_tab_header', this.hostHeaderLabel))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .ellipsisMode(EllipsisMode.CENTER)
          } else {
            Text(this.hostHeaderLabel)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .ellipsisMode(EllipsisMode.CENTER)
          }
          Text(
            $r(
              'app.string.briefing_tab_counts',
              this.scopedDecisions.length,
              this.scopedBriefing?.counts.running ?? 0,
              this.scopedBriefing?.counts.done_recent ?? 0
            )
          )
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({
        left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        top: this.compactSheetMode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM,
        bottom: this.compactSheetMode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .width('100%')

      if (this.briefingListItems.length === 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          SymbolGlyph($r('sys.symbol.checkmark_circle'))
            .fontSize(28)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.statusDirect])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
          Text($r('app.string.briefing_tab_all_clear'))
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            .textAlign(TextAlign.Center)
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          Repeat<ScopedBriefingListItem>(this.briefingListItems)
            .key((row: ScopedBriefingListItem): string => row.key)
            .templateId((row: ScopedBriefingListItem): string => row.kind)
            .template('decision', (ri: RepeatItem<ScopedBriefingListItem>) => {
              ListItem() {
                if (ri.item.decision !== null) {
                  Column({ space: OrbitTokens.SPACE_XS }) {
                    Text(
                      ri.item.decision.agent_title.length > 0
                        ? ri.item.decision.agent_title
                        : ri.item.decision.kind
                    )
                      .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${ri.item.decision.host_name} · ${ri.item.decision.summary}`)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(
                    orbitInteractiveRowBg(ORBIT_COLOR.listCard, ORBIT_COLOR.headerBtnPressed, true)
                  )
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .shadow(ShadowStyle.OUTER_DEFAULT_XS)
                  .hoverEffect(HoverEffect.Highlight)
                  .alignItems(HorizontalAlign.Start)
                  .onClick((): void => {
                    const dec = ri.item.decision;
                    if (
                      dec !== null &&
                      dec.host_id === this.boundHostId &&
                      (this.boundAgentId.length === 0 || dec.agent_id === this.boundAgentId)
                    ) {
                      this.store.triggerHapticPreset('selection');
                      this.store.openSessionFromDeepLink(dec.host_id, dec.agent_id, 'permission_required');
                    }
                  })
                }
              }
            })
            .template('workers_header', (ri: RepeatItem<ScopedBriefingListItem>) => {
              ListItem() {
                OrbitSectionHeader({
                  title: $r('app.string.briefing_tab_workers_section', ri.item.workersCount),
                  isFirst: ri.item.isFirstSection
                })
              }
            })
            .template('worker', (ri: RepeatItem<ScopedBriefingListItem>) => {
              ListItem() {
                if (ri.item.worker !== null) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row()
                      .width(OrbitTokens.DOT_SIZE_LG)
                      .height(OrbitTokens.DOT_SIZE_LG)
                      .borderRadius(4)
                      .backgroundColor(this.renderWorkerDotColor(ri.item.worker.state))
                      .flexShrink(0)
                    Column({ space: OrbitTokens.SPACE_MICRO }) {
                      Text(
                        ri.item.worker.title.trim().length > 0
                          ? ri.item.worker.title.trim()
                          : ri.item.worker.agent_id
                      )
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      if (
                        ri.item.worker.step_preview.trim().length > 0 ||
                        ri.item.worker.host_name.trim().length > 0
                      ) {
                        Text(
                          ri.item.worker.step_preview.trim().length > 0
                            ? `${ri.item.worker.host_name} · ${ri.item.worker.step_preview.trim()}`
                            : ri.item.worker.host_name
                        )
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(
                    orbitInteractiveRowBg(ORBIT_COLOR.listCard, ORBIT_COLOR.headerBtnPressed, true)
                  )
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .shadow(ShadowStyle.OUTER_DEFAULT_XS)
                  .hoverEffect(HoverEffect.Highlight)
                  .alignItems(VerticalAlign.Center)
                  .onClick((): void => {
                    const w = ri.item.worker;
                    if (w !== null) {
                      this.store.triggerHapticPreset('selection');
                      this.store.openSessionFromDeepLink(w.host_id, w.agent_id, '');
                    }
                  })
                }
              }
            })
            .each((_ri: RepeatItem<ScopedBriefingListItem>) => {
              ListItem() {}
            })
            .virtualScroll({ totalCount: this.briefingListItems.length })
        }
        .width('100%')
        .layoutWeight(1)
        .cachedCount(6)
        .padding({
          left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: 0
        })
        .contentEndOffset(
          this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_SM
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        )
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
