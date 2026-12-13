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
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitInputModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitInputSubhead,
  orbitTextBody,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitHeaderIconButton,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import {
  OrbitAgentListItem,
  buildProviderModelLabelIndex,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveCompactAgentModelLabelFromIndex,
  resolveCrewSubagentDepth,
  resolveCrewSubagentRowStatus
} from '../common/OrbitAgentListItem';

const CREW_STEER_INPUT_MOD: OrbitInputModifier = orbitInputSubhead(
  ORBIT_COLOR.fgPrimary,
  ORBIT_COLOR.fgMuted,
  ORBIT_COLOR.recessed
);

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
  readonly secondaryMetaEllipsisMode: EllipsisMode;
  readonly canSteer: boolean;
}

/**
 * Isolated Crew row subcomponent backed by canonical `@ReusableV2 OrbitAgentListItem`
 * with an optional collapsible inline Steer drawer.
 */
@ReusableV2
@ComponentV2
struct OrbitCrewMemberRow {
  @Param @Require row: OrbitCrewRowProjection;
  @Param isSteering: boolean = false;
  @Param steerDraft: string = '';
  @Event onOpen: () => void = (): void => {};
  @Event onToggleSteer: () => void = (): void => {};
  @Event onSteerDraftChange: (val: string) => void = (_val: string): void => {};
  @Event onSubmitSteer: () => void = (): void => {};
  @Event onArchive: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToRecycle(): void {
    // Stateless reusable shell; parent owns active steering state keyed by stableKey.
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        OrbitAgentListItem({
          variant: 'row',
          compactHeader: true,
          title: this.row.title,
          status: this.row.status,
          statusLabel: this.row.statusLabel,
          characterId: this.row.characterId,
          avatarSeedKey: this.row.avatarSeedKey,
          provider: this.row.provider,
          modelLabel: this.row.modelLabel,
          effortLabel: this.row.effortLabel,
          agentLabel: this.row.agentLabel,
          depth: this.row.depth,
          indentLevel: this.row.indentLevel,
          secondaryMeta: this.row.secondaryMeta,
          secondaryMetaEllipsisMode: this.row.secondaryMetaEllipsisMode,
          surfaceColor: ORBIT_COLOR.listCard,
          triggerHaptic: true,
          onItemClick: (): void => {
            this.onOpen();
          }
        })
          .layoutWeight(1)

        if (this.row.canSteer) {
          Button($r('app.string.subagent_steer_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .hoverEffect(HoverEffect.Highlight)
            .flexShrink(0)
            .onClick((): void => {
              this.onToggleSteer();
            })
        }

        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.archivebox'),
          iconSize: 16,
          iconColor: ORBIT_COLOR.iconSecondary,
          accessibilityLabel: $r('app.string.subagent_archive_a11y'),
          buttonSize: OrbitTokens.HIT_COMPACT,
          useImmersiveMaterial: false,
          showFallbackBorder: false,
          triggerHaptic: false,
          onAction: (): void => {
            this.onArchive();
          }
        })
          .flexShrink(0)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.isSteering && this.row.canSteer) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          TextInput({ placeholder: $r('app.string.subagent_steer_guidance_placeholder'), text: this.steerDraft })
            .attributeModifier(CREW_STEER_INPUT_MOD)
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .layoutWeight(1)
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string): void => {
              this.onSteerDraftChange(val);
            })
            .enterKeyType(EnterKeyType.Send)
            .onSubmit((): void => {
              this.onSubmitSteer();
            })

          Button($r('app.string.action_send'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_LG,
              right: OrbitTokens.SPACE_LG,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .enabled(this.steerDraft.trim().length > 0)
            .flexShrink(0)
            .onClick((): void => {
              this.onSubmitSteer();
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
      }
    }
    .width('100%')
    .padding(OrbitTokens.SPACE_MD)
    .borderRadius(OrbitTokens.RADIUS_LG)
    .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
  }
}

/**
 * Right Side Panel Subagent Crew manager.
 * Strictly isolated to `tab.parentHostId`/`tab.hostId` and `tab.parentAgentId`/`tab.agentId`,
 * preserving every descendant's actual `host_id` for inspection, Steer, and fail-closed Archive.
 */
@ComponentV2
export struct OrbitSubagentCrewPanel {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private steeringSubagentKey: string = '';
  @Local private steerDraft: string = '';

  private lastTargetKey: string = '';
  private lastPrewarmSig: string = '';
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.lastTargetKey = this.computeTargetKey();
    if (this.boundHostId.length > 0) {
      this.store.ensureScopedHostDetailAsync(this.boundHostId);
    }
    this.scheduleProviderPrewarmIfNeeded();
  }

  aboutToDisappear(): void {
    this.store.shellStore.setTextInputFocused(false);
  }

  @Monitor('tab', 'scopeKey')
  onTargetChanged(_mon: IMonitor): void {
    const nextKey = this.computeTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.lastTargetKey = nextKey;
      this.lastPrewarmSig = '';
      if (this.steeringSubagentKey.length > 0) {
        this.store.shellStore.setTextInputFocused(false);
      }
      this.steeringSubagentKey = '';
      this.steerDraft = '';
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
      const canSteer = childId.length > 0;
      const liveCard = canSteer && actualHost.length > 0
        ? this.store.findAgentCardOnHost(actualHost, childId)
        : null;
      const depth = resolveCrewSubagentDepth(sub, this.boundRootAgentId, this.boundHostId, findAgent);
      const indentLevel = depth > 1 ? Math.min(5, depth - 1) : 0;
      const remoteHostTag = actualHost.length > 0 && actualHost !== this.boundHostId
        ? ((sub.host_name !== undefined && sub.host_name !== null && sub.host_name.trim().length > 0)
          ? sub.host_name.trim()
          : actualHost)
        : '';
      const preview = sub.prompt_preview.trim();
      let secondaryMeta = '';
      let ellipsisMode = EllipsisMode.END;
      if (remoteHostTag.length > 0 && preview.length > 0) {
        secondaryMeta = `${remoteHostTag} · ${preview}`;
        ellipsisMode = EllipsisMode.END;
      } else if (remoteHostTag.length > 0) {
        secondaryMeta = remoteHostTag;
        ellipsisMode = EllipsisMode.CENTER;
      } else if (preview.length > 0) {
        secondaryMeta = preview;
        ellipsisMode = EllipsisMode.END;
      }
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
        provider: liveCard !== null ? liveCard.provider : (sub.provider ?? ''),
        modelLabel: liveCard !== null
          ? resolveCompactAgentModelLabelFromIndex(liveCard, getModelIndex(actualHost))
          : (sub.model ?? ''),
        effortLabel: resolveAgentEffortDisplay(liveCard),
        agentLabel: resolveAgentFallbackLabel(liveCard),
        depth: depth,
        indentLevel: indentLevel,
        secondaryMeta: secondaryMeta,
        secondaryMetaEllipsisMode: ellipsisMode,
        canSteer: canSteer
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

  private submitSteer(sub: SessionSubagentEntryDto): void {
    const clean = this.steerDraft.trim();
    if (clean.length === 0 || sub.child_agent_id === null || sub.child_agent_id.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.shellStore.setTextInputFocused(false);
    const childHostId = resolveSubagentActualHostId(sub, this.boundHostId);
    const ok = this.store.steerScopedAgent(childHostId, sub.child_agent_id, clean);
    if (ok) {
      this.steerDraft = '';
      this.steeringSubagentKey = '';
    }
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
        List({ space: OrbitTokens.SPACE_SM }) {
          Repeat<OrbitCrewRowProjection>(this.crewRows)
            .each((ri: RepeatItem<OrbitCrewRowProjection>): void => {
              ListItem() {
                OrbitCrewMemberRow({
                  row: ri.item,
                  isSteering: this.steeringSubagentKey === ri.item.stableKey,
                  steerDraft: this.steeringSubagentKey === ri.item.stableKey ? this.steerDraft : '',
                  onOpen: (): void => {
                    this.openSubagentTab(ri.item.sub);
                  },
                  onToggleSteer: (): void => {
                    const key = ri.item.stableKey;
                    const closing = this.steeringSubagentKey === key;
                    if (closing) {
                      dismissHarmonyKeyboard(this.getUIContext());
                      this.store.shellStore.setTextInputFocused(false);
                    }
                    this.store.triggerHapticPreset('selection');
                    OrbitTheme.animateDisclosure(
                      this.getUIContext(),
                      this.store.shellStore.reducedMotion,
                      (): void => {
                        this.steeringSubagentKey = closing ? '' : key;
                        this.steerDraft = '';
                      }
                    );
                  },
                  onSteerDraftChange: (val: string): void => {
                    this.steerDraft = val;
                  },
                  onSubmitSteer: (): void => {
                    this.submitSteer(ri.item.sub);
                  },
                  onArchive: (): void => {
                    this.store.archiveScopedSubagent(this.boundHostId, this.boundRootAgentId, ri.item.sub);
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
          bottom: this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_SM
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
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
