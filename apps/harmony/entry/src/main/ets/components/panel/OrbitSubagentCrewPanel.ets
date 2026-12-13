import {
  AgentCardDto,
  SessionSubagentEntryDto,
  isSubagentSettledStatus,
  resolveSubagentActualHostId,
  resolveSubagentDirectParentAgentId,
  resolveSubagentDirectParentHostId
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  OrbitSidePanelTab,
  encodeSidePanelKeyTuple
} from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_CONTAINED_SCROLL,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitInteractiveRowBg,
  orbitTextBody,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  dismissHarmonyKeyboard,
  isListScrollerTrulyAtTop,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  shouldSuppressDrawerSwipeClick
} from '../shell/DrawerGestureLogic';
import {
  OrbitAgentListItem,
  buildProviderModelLabelIndex,
  resolveAgentFallbackLabel,
  resolveCompactAgentModelLabelFromIndex,
  resolveCompactModelLabelFromIndex,
  resolveCrewSubagentDepth,
  resolveCrewSubagentRowStatus,
  resolveSubagentEffortDisplay
} from '../common/OrbitAgentListItem';

export function isCrewSubagentTab(tab: OrbitSidePanelTab | null): boolean {
  return tab !== null && tab.kind === 'subagent' && tab.tabId.startsWith('crew:');
}

export function resolveCrewBoundHostId(tab: OrbitSidePanelTab): string {
  if (tab.parentHostId !== null && tab.parentHostId.length > 0) {
    return tab.parentHostId;
  }
  return tab.hostId;
}

export function resolveCrewBoundRootAgentId(tab: OrbitSidePanelTab): string {
  if (tab.parentAgentId !== undefined && tab.parentAgentId !== null && tab.parentAgentId.length > 0) {
    return tab.parentAgentId;
  }
  return tab.agentId !== null ? tab.agentId : '';
}

export function readCrewSubagentsForTab(
  store: OrbitHarmonyStore,
  tab: OrbitSidePanelTab
): SessionSubagentEntryDto[] {
  const hostId = resolveCrewBoundHostId(tab);
  const rootAgentId = resolveCrewBoundRootAgentId(tab);
  if (hostId.length === 0 || rootAgentId.length === 0) {
    return [];
  }
  const sess = store.stageStore.getSession(hostId, rootAgentId);
  const sessAuxRev = sess !== null ? sess.auxRevision : 0;
  const sessTurnKey = sess !== null ? sess.activeTurnKey : '';
  const _rev =
    sessAuxRev +
    store.stageStore.activeAuxRevision +
    store.panelDataRevision +
    store.fleetStore.hostDetailRevision +
    store.archivedSubagentKeys.length;
  if (_rev < 0 || sessTurnKey === '\u0000') {
    return [];
  }
  return store.getScopedSubagentsForSession(hostId, rootAgentId);
}

export function countSettledCrewSubagents(
  store: OrbitHarmonyStore,
  tab: OrbitSidePanelTab
): number {
  let n = 0;
  const list = readCrewSubagentsForTab(store, tab);
  for (let i = 0; i < list.length; i += 1) {
    if (isSubagentSettledStatus(list[i].status)) {
      n += 1;
    }
  }
  return n;
}

/**
 * Compact capsule button for batch-archiving settled subagents in a Crew tab header.
 * Visually `CONTROL_PILL_MD` (`32vp`) to pair cleanly with the `40vp` circular close button,
 * expanded to `HIT_COMPACT` (`40vp`) vertical touch target via `responseRegion`.
 */
@ComponentV2
export struct OrbitCrewArchiveDoneButton {
  @Param @Require tab: OrbitSidePanelTab;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  build() {
    Button($r('app.string.subagent_archive_done'), { type: ButtonType.Capsule, stateEffect: true })
      .attributeModifier(
        orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
      )
      .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .responseRegion({
        x: 0,
        y: -4,
        width: '100%',
        height: OrbitTokens.HIT_COMPACT
      })
      .hoverEffect(HoverEffect.Highlight)
      .accessibilityText($r('app.string.subagent_archive_done'))
      .flexShrink(0)
      .onClick((): void => {
        const list = readCrewSubagentsForTab(this.store, this.tab);
        const settledCount = countSettledCrewSubagents(this.store, this.tab);
        if (settledCount <= 0) {
          return;
        }
        const hostId = resolveCrewBoundHostId(this.tab);
        const rootAgentId = resolveCrewBoundRootAgentId(this.tab);
        this.getUIContext().showAlertDialog({
          title: $r('app.string.subagent_archive_done_confirm_title', settledCount),
          message: $r('app.string.subagent_archive_done_confirm_message'),
          autoCancel: true,
          primaryButton: {
            value: $r('app.string.action_cancel'),
            fontColor: ORBIT_COLOR.fgSecondary,
            action: (): void => {}
          },
          secondaryButton: {
            value: $r('app.string.subagent_archive_done'),
            fontColor: ORBIT_COLOR.accentPrimary,
            action: (): void => {
              this.store.archiveSettledSubagentsForSession(hostId, rootAgentId, list);
            }
          }
        });
      })
  }
}

interface OrbitCrewRowProjection {
  readonly stableKey: string;
  readonly sub: SessionSubagentEntryDto;
  readonly title: string;
  readonly status: string;
  readonly statusLabel: ResourceStr;
  readonly characterId: string;
  readonly avatarSeedKey: string;
  readonly provider: string;
  readonly modelLabel: string;
  readonly effortLabel: string;
  readonly agentLabel: string;
  readonly depth: number;
  readonly indentLevel: number;
  readonly secondaryMeta: string;
}

const CREW_CARD_BORDER_DEFAULT: BorderOptions = {
  width: OrbitTokens.HAIRLINE,
  color: ORBIT_COLOR.hairline
};
const CREW_CARD_BORDER_WARNING: BorderOptions = {
  width: 1,
  color: ORBIT_COLOR.statusWarning
};
const CREW_CARD_BORDER_DANGER: BorderOptions = {
  width: 1,
  color: ORBIT_COLOR.statusDanger
};

@ReusableV2
@ComponentV2
struct OrbitCrewMemberCard {
  @Param @Require row: OrbitCrewRowProjection;
  @Event onOpen: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToRecycle(): void {
    // Stateless reusable card shell.
  }

  private resolvedCardBg(): ResourceColor {
    if (this.row.status === 'awaiting_permission') {
      return ORBIT_COLOR.statusWarningSoft;
    }
    return ORBIT_COLOR.subtleSurface;
  }

  private resolvedCardBorder(): BorderOptions {
    if (this.row.status === 'awaiting_permission') {
      return CREW_CARD_BORDER_WARNING;
    }
    if (this.row.status === 'failed') {
      return CREW_CARD_BORDER_DANGER;
    }
    return CREW_CARD_BORDER_DEFAULT;
  }

  build() {
    Row() {
      Row() {
        OrbitAgentListItem({
          variant: 'row',
          compactHeader: true,
          interactive: false,
          title: this.row.title,
          status: this.row.status,
          statusLabel: this.row.statusLabel,
          showStatusText: false,
          characterId: this.row.characterId,
          avatarSeedKey: this.row.avatarSeedKey,
          avatarSizeVp: this.row.indentLevel > 0 ? 24 : 28,
          provider: this.row.provider,
          modelLabel: this.row.modelLabel,
          effortLabel: this.row.effortLabel,
          agentLabel: this.row.agentLabel,
          depth: this.row.depth,
          indentLevel: 0,
          secondaryMeta: this.row.secondaryMeta,
          surfaceColor: this.resolvedCardBg()
        })
          .width('100%')
      }
      .layoutWeight(1)
      .padding({ left: 14, right: 14, top: 10, bottom: 10 })
      .borderRadius(OrbitTokens.RADIUS_LG)
      .attributeModifier(
        orbitInteractiveRowBg(this.resolvedCardBg(), ORBIT_COLOR.headerBtnPressed, true)
      )
      .border(this.resolvedCardBorder())
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        if (shouldSuppressDrawerSwipeClick()) {
          return;
        }
        this.store.triggerHapticPreset('selection');
        this.onOpen();
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
    }
    .width('100%')
    .padding({ left: this.row.indentLevel * 14 })
  }
}

/**
 * Right Side Panel Subagent Crew manager aligned 1:1 with Desktop `SubagentCrewList`.
 * Strict 2-line `OrbitAgentListItem` rows (`[Avatar] Title` / `[Provider][Model Effort] · Status`),
 * zero per-row archive/steer/chevron clutter, preserving batch "Archive Done" in the sheet header.
 */
@ComponentV2
export struct OrbitSubagentCrewPanel {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private allowSheetPullDismiss: boolean = true;

  private readonly crewListScroller: Scroller = new Scroller();
  private firstVisibleIndex: number = 0;
  private lastTargetKey: string = '';
  private lastPrewarmSig: string = '';
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  private syncSheetPullDismissState(): void {
    const topPad = this.compactSheetMode ? OrbitTokens.SPACE_MD : OrbitTokens.SPACE_SM;
    const next =
      this.crewRows.length === 0 ||
      isListScrollerTrulyAtTop(this.crewListScroller, this.firstVisibleIndex, topPad);
    if (this.allowSheetPullDismiss !== next) {
      this.allowSheetPullDismiss = next;
    }
  }

  aboutToAppear(): void {
    this.lastTargetKey = this.computeTargetKey();
    if (this.boundHostId.length > 0) {
      this.store.ensureScopedHostDetailAsync(this.boundHostId);
    }
    this.scheduleProviderPrewarmIfNeeded();
  }

  @Monitor('tab', 'scopeKey')
  onTargetChanged(_mon: IMonitor): void {
    const nextKey = this.computeTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.lastTargetKey = nextKey;
      this.lastPrewarmSig = '';
      if (this.boundHostId.length > 0) {
        this.store.ensureScopedHostDetailAsync(this.boundHostId);
      }
      this.scheduleProviderPrewarmIfNeeded();
    }
  }

  @Monitor('subagents')
  onSubagentsChanged(_mon: IMonitor): void {
    this.scheduleProviderPrewarmIfNeeded();
  }

  private scheduleProviderPrewarmIfNeeded(): void {
    const list = this.subagents;
    if (this.boundHostId.length === 0 || this.boundRootAgentId.length === 0 || list.length === 0) {
      return;
    }
    const sig = `${this.boundHostId}|${this.boundRootAgentId}|${list.length}`;
    if (sig === this.lastPrewarmSig) {
      return;
    }
    this.lastPrewarmSig = sig;
    this.store.prewarmCrewProviderSubagents(this.boundHostId, this.boundRootAgentId, list);
  }

  private computeTargetKey(): string {
    return `${this.scopeKey}|${this.tab.tabId}|${this.boundHostId}|${this.boundRootAgentId}`;
  }

  @Computed
  get boundHostId(): string {
    return resolveCrewBoundHostId(this.tab);
  }

  @Computed
  get boundRootAgentId(): string {
    return resolveCrewBoundRootAgentId(this.tab);
  }

  @Computed
  get subagents(): SessionSubagentEntryDto[] {
    return readCrewSubagentsForTab(this.store, this.tab);
  }

  @Computed
  get crewRows(): OrbitCrewRowProjection[] {
    const _rev = this.store.fleetStore.hostDetailRevision;
    const list = this.subagents;
    if (_rev < 0 || list.length === 0) {
      return [];
    }
    const defaultRole = this.store.resolveResourceText($r('app.string.subagent_default_role'), 'Subagent');
    const rootCard = this.store.findAgentCardOnHost(this.boundHostId, this.boundRootAgentId);
    const parentProvider = rootCard !== null ? rootCard.provider.trim() : '';
    const modelIndexByHost = new Map<string, Map<string, Map<string, string>>>();
    const getModelIndex = (hostId: string): Map<string, Map<string, string>> => {
      const existing = modelIndexByHost.get(hostId);
      if (existing !== undefined) {
        return existing;
      }
      const detail = this.store.getScopedHostDetail(hostId);
      const created = buildProviderModelLabelIndex(detail !== null ? detail.provider_catalogs : []);
      modelIndexByHost.set(hostId, created);
      return created;
    };
    const findAgent = (hostId: string, agentId: string): AgentCardDto | null =>
      this.store.findAgentCardOnHost(hostId, agentId);

    const out: OrbitCrewRowProjection[] = [];
    for (let i = 0; i < list.length; i += 1) {
      const sub = list[i];
      const stableKey = this.subagentKey(sub);
      const actualHost = resolveSubagentActualHostId(sub, this.boundHostId);
      const childId = sub.child_agent_id !== null ? sub.child_agent_id.trim() : '';
      const liveCard = childId.length > 0 && actualHost.length > 0
        ? this.store.findAgentCardOnHost(actualHost, childId)
        : null;
      const depth = resolveCrewSubagentDepth(sub, this.boundRootAgentId, this.boundHostId, findAgent);
      const indentLevel = depth > 1 ? Math.min(5, depth - 1) : 0;
      const remoteHostTag = actualHost.length > 0 && actualHost !== this.boundHostId
        ? ((sub.host_name !== undefined && sub.host_name !== null && sub.host_name.trim().length > 0)
          ? sub.host_name.trim()
          : actualHost)
        : '';
      const subProv = (sub.provider ?? '').trim();
      const resolvedProvider = liveCard !== null
        ? liveCard.provider
        : (subProv.length > 0 ? subProv : parentProvider);
      const resolvedModelLabel = liveCard !== null
        ? resolveCompactAgentModelLabelFromIndex(liveCard, getModelIndex(actualHost))
        : resolveCompactModelLabelFromIndex(resolvedProvider, sub.model, getModelIndex(actualHost));
      const showModel = resolvedModelLabel.length > 0 && depth < 4;
      const wireLower = (sub.status ?? '').trim().toLowerCase();
      const roleTrim = sub.role.trim();
      const provId = (sub.provider_subagent_id !== undefined && sub.provider_subagent_id !== null)
        ? sub.provider_subagent_id.trim()
        : '';
      out.push({
        stableKey: stableKey,
        sub: sub,
        title: roleTrim.length > 0 ? roleTrim : defaultRole,
        status: resolveCrewSubagentRowStatus(sub, liveCard),
        statusLabel: wireLower === 'denied' ? $r('app.string.subagent_status_denied') : '',
        characterId: (sub.avatar_slug ?? '').trim(),
        avatarSeedKey: childId.length > 0 ? childId : (provId.length > 0 ? provId : sub.id),
        provider: resolvedProvider,
        modelLabel: resolvedModelLabel,
        effortLabel: resolveSubagentEffortDisplay(liveCard, resolvedProvider, sub.model),
        agentLabel: resolveAgentFallbackLabel(liveCard),
        depth: depth,
        indentLevel: indentLevel,
        secondaryMeta: remoteHostTag.length > 0 && !showModel ? remoteHostTag : ''
      });
    }
    return out;
  }

  @Computed
  get settledCount(): number {
    let n = 0;
    const list = this.subagents;
    for (let i = 0; i < list.length; i += 1) {
      if (isSubagentSettledStatus(list[i].status)) {
        n += 1;
      }
    }
    return n;
  }

  private subagentKey(sub: SessionSubagentEntryDto): string {
    const actualHost = resolveSubagentActualHostId(sub, this.boundHostId);
    if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
      return encodeSidePanelKeyTuple(['crew_managed', actualHost, sub.child_agent_id.trim()]);
    }
    const directParentHost = resolveSubagentDirectParentHostId(sub, this.boundHostId);
    const directParentAgent = resolveSubagentDirectParentAgentId(sub, this.boundRootAgentId);
    const provId = (
      sub.provider_subagent_id !== undefined &&
      sub.provider_subagent_id !== null &&
      sub.provider_subagent_id.trim().length > 0
    )
      ? sub.provider_subagent_id.trim()
      : sub.id.trim();
    return encodeSidePanelKeyTuple(['crew_provider', directParentHost, directParentAgent, provId]);
  }

  private openSubagentTab(sub: SessionSubagentEntryDto): void {
    this.store.openSubagentEntryInRootScope(
      this.boundHostId,
      this.boundRootAgentId,
      sub,
      this.tab.cwd
    );
  }

  build() {
    Column({ space: 0 }) {
      if (!this.compactSheetMode) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Text($r('app.string.sidepanel_tile_subagent'))
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (this.settledCount > 0) {
            OrbitCrewArchiveDoneButton({ tab: this.tab })
          }
        }
        .width('100%')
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

      if (this.crewRows.length === 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          SymbolGlyph($r('sys.symbol.person_2'))
            .fontSize(28)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.fgMuted])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
          Text($r('app.string.subagent_empty_session'))
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            .textAlign(TextAlign.Center)
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: OrbitTokens.SPACE_SM, scroller: this.crewListScroller }) {
          Repeat<OrbitCrewRowProjection>(this.crewRows)
            .each((ri: RepeatItem<OrbitCrewRowProjection>): void => {
              ListItem() {
                OrbitCrewMemberCard({
                  row: ri.item,
                  onOpen: (): void => {
                    this.openSubagentTab(ri.item.sub);
                  }
                })
              }
            })
            .key((row: OrbitCrewRowProjection): string => `crew_row_${row.stableKey}`)
            .virtualScroll({ totalCount: this.crewRows.length })
        }
        .width('100%')
        .layoutWeight(1)
        .cachedCount(6)
        .padding({
          left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
          top: this.compactSheetMode ? OrbitTokens.SPACE_MD : OrbitTokens.SPACE_SM,
          bottom: 0
        })
        .contentEndOffset(
          this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_SM
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        )
        .scrollBar(BarState.Auto)
        .edgeEffect(this.allowSheetPullDismiss ? EdgeEffect.None : EdgeEffect.Spring)
        .nestedScroll(
          this.allowSheetPullDismiss ? ORBIT_SHEET_NESTED_SCROLL : ORBIT_SHEET_CONTAINED_SCROLL
        )
        .onScrollIndex((start: number): void => {
          this.firstVisibleIndex = start;
          if (start > 0 && this.allowSheetPullDismiss) {
            this.allowSheetPullDismiss = false;
          }
        })
        .onScrollStop((): void => {
          this.syncSheetPullDismissState();
        })
        .onTouch((ev: TouchEvent): void => {
          if (ev.type === TouchType.Down) {
            this.syncSheetPullDismissState();
          }
        })
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
