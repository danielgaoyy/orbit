import {
  BriefingDecisionDto,
  BriefingWorkerDto,
  PersonalAgentBriefingDto,
  TimelineItemDto,
  nonBlankPath,
  orbitTextHashSig
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitPersonalAgentStore } from '../../model/stores/OrbitPersonalAgentStore';
import {
  OrbitSidePanelTab,
  encodeSidePanelKeyTuple
} from '../../model/stores/OrbitSidePanelStore';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import {
  OrbitStageTurnModel,
  OrbitTimelineItemModel
} from '../../model/viewmodels/OrbitStageModels';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitInputSubhead,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitIcon, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';
import { RichMarkdownView } from '../stage/RichMarkdownView';
import { StagePromptBubble } from '../stage/StagePromptBubble';

function summarizeScopedItem(item: TimelineItemDto): string {
  if ((item.text ?? '').trim().length > 0) {
    return (item.text ?? '').trim();
  }
  if ((item.summary_title ?? '').trim().length > 0) {
    return (item.summary_title ?? '').trim();
  }
  if (item.detail !== undefined) {
    if ((item.detail.command ?? '').trim().length > 0) {
      return `$ ${(item.detail.command ?? '').trim()}`;
    }
    if ((item.detail.path ?? '').trim().length > 0) {
      return (item.detail.path ?? '').trim();
    }
    if ((item.detail.tool_name ?? '').trim().length > 0) {
      return (item.detail.tool_name ?? '').trim();
    }
  }
  return item.item_type;
}

function summarizeTimelineModel(item: OrbitTimelineItemModel): string {
  if (item.rawText.trim().length > 0) {
    return item.rawText.trim();
  }
  if (item.title.trim().length > 0) {
    return item.title.trim();
  }
  if (item.detail !== null) {
    if ((item.detail.command ?? '').trim().length > 0) {
      return `$ ${(item.detail.command ?? '').trim()}`;
    }
    if ((item.detail.path ?? '').trim().length > 0) {
      return (item.detail.path ?? '').trim();
    }
    if ((item.detail.tool_name ?? '').trim().length > 0) {
      return (item.detail.tool_name ?? '').trim();
    }
  }
  return item.itemType;
}

function turnLiveSegmentsContainKey(turn: OrbitStageTurnModel, itemKey: string): boolean {
  for (let i = 0; i < turn.liveSegments.length; i++) {
    const seg = turn.liveSegments[i];
    if (seg.item !== null && seg.item.itemKey === itemKey) {
      return true;
    }
    for (let j = 0; j < seg.items.length; j++) {
      if (seg.items[j].itemKey === itemKey) {
        return true;
      }
    }
  }
  return false;
}

function countSessionRenderedItems(session: OrbitStageSession): number {
  let count = 0;
  for (let i = 0; i < session.turns.length; i++) {
    const turn = session.turns[i];
    if (turn.userPrompt !== null) {
      count += 1;
    }
    if (turn.agentMessage !== null) {
      count += 1;
    }
    count += turn.foldedSteps.length;
    for (let j = 0; j < turn.liveSegments.length; j++) {
      const seg = turn.liveSegments[j];
      if (seg.item !== null) {
        count += 1;
      }
      count += seg.items.length;
    }
    if (turn.terminalReply !== null && !turnLiveSegmentsContainKey(turn, turn.terminalReply.itemKey)) {
      count += 1;
    }
    count += turn.notices.length;
  }
  return count;
}

function resolveFriendlyHostLabel(store: OrbitHarmonyStore, hostId: string): string {
  const clean = hostId.trim();
  if (clean.length === 0) {
    return '';
  }
  const hosts = store.hosts;
  for (let i = 0; i < hosts.length; i++) {
    if (hosts[i].host_id === clean) {
      const name = hosts[i].display_name.trim();
      if (name.length > 0) {
        return name;
      }
    }
  }
  return clean;
}

function timelineItemTypeResource(itemType: string): Resource {
  const t = itemType.trim().toLowerCase();
  if (t === 'assistant_message' || t === 'agent_message') {
    return $r('app.string.timeline_type_assistant');
  }
  if (t === 'user_prompt' || t === 'user_message') {
    return $r('app.string.timeline_type_user');
  }
  if (t === 'tool_call') {
    return $r('app.string.timeline_type_tool');
  }
  if (t === 'assistant_thinking' || t === 'thinking') {
    return $r('app.string.timeline_type_thinking');
  }
  if (t === 'system_notice' || t === 'notice' || t === 'error') {
    return $r('app.string.timeline_type_notice');
  }
  return $r('app.string.timeline_type_event');
}

/**
 * Fine-grained incremental card consuming `@ObservedV2 OrbitTimelineItemModel` directly so ArkUI V2
 * updates mutated text/blocks in-place without rescanning or re-allocating the entire timeline window (P1-4).
 */
@ComponentV2
struct OrbitScopedTimelineModelCard {
  @Param @Require item: OrbitTimelineItemModel;
  @Param renderMarkdown: boolean = true;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  private isMarkdownMessage(): boolean {
    const t = this.item.itemType.trim().toLowerCase();
    return this.renderMarkdown && (t === 'assistant_message' || t === 'agent_message');
  }

  private isUserPromptMessage(): boolean {
    const t = this.item.itemType.trim().toLowerCase();
    return t === 'user_prompt' || t === 'user_message';
  }

  build() {
    if (this.isUserPromptMessage()) {
      StagePromptBubble({
        displayText: this.item.displayText.trim().length > 0 ? this.item.displayText : this.item.rawText,
        slashDirective: this.item.slashDirective,
        badges: this.item.badges,
        inferredBadges: this.item.inferredBadges,
        hostId: this.hostId,
        agentId: this.agentId,
        cwd: this.cwd,
        timestampMs: this.item.startedAtMs,
        showActions: true,
        canRewind: false
      })
    } else {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text(timelineItemTypeResource(this.item.itemType))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          Blank()
          Text(`#${this.item.seq}`)
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
        }
        .width('100%')

        if (this.isMarkdownMessage()) {
          if (this.item.blocks.length > 0) {
            RichMarkdownView({
              modelBlocks: this.item.blocks,
              fallbackText: this.item.rawText,
              hostId: this.hostId,
              cwd: this.cwd
            })
          } else {
            RichMarkdownView({
              blocks: this.store.parseMarkdownBlocksForPreview(this.item.rawText),
              fallbackText: this.item.rawText,
              hostId: this.hostId,
              cwd: this.cwd
            })
          }
        } else {
          Text(summarizeTimelineModel(this.item))
            .attributeModifier(
              this.item.itemType === 'tool_call'
                ? orbitTextMono(ORBIT_COLOR.fgPrimary)
                : orbitTextBody(ORBIT_COLOR.fgPrimary)
            )
            .width('100%')
            .copyOption(CopyOptions.LocalDevice)
        }
      }
      .width('100%')
      .padding(OrbitTokens.SPACE_MD)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .backgroundColor(ORBIT_COLOR.listCard)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .alignItems(HorizontalAlign.Start)
    }
  }
}

/**
 * Flattened virtualized renderer for managed subagent & sibling peer timelines (P1-4).
 * Reuses `@ObservedV2 OrbitTimelineItemModel` instances with `Repeat.virtualScroll` and zero
 * drop-shadow overdraw so side-panel timelines scroll at 120Hz alongside the main Stage.
 */
@ComponentV2
struct OrbitScopedStageTurnList {
  @Param @Require session: OrbitStageSession;
  @Param renderMarkdown: boolean = true;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';

  @Computed
  get flatItems(): OrbitTimelineItemModel[] {
    const out: OrbitTimelineItemModel[] = [];
    const turns = this.session.turns;
    for (let i = 0; i < turns.length; i++) {
      const turn = turns[i];
      if (turn.userPrompt !== null) {
        out.push(turn.userPrompt);
      }
      if (turn.agentMessage !== null) {
        out.push(turn.agentMessage);
      }
      for (let j = 0; j < turn.foldedSteps.length; j++) {
        out.push(turn.foldedSteps[j]);
      }
      for (let j = 0; j < turn.liveSegments.length; j++) {
        const seg = turn.liveSegments[j];
        if (seg.item !== null) {
          out.push(seg.item);
        }
        for (let k = 0; k < seg.items.length; k++) {
          out.push(seg.items[k]);
        }
      }
      if (
        turn.terminalReply !== null &&
        !turnLiveSegmentsContainKey(turn, turn.terminalReply.itemKey)
      ) {
        out.push(turn.terminalReply);
      }
      for (let j = 0; j < turn.notices.length; j++) {
        out.push(turn.notices[j]);
      }
    }
    return out;
  }

  build() {
    List({ space: OrbitTokens.SPACE_SM }) {
      Repeat<OrbitTimelineItemModel>(this.flatItems)
        .each((ri: RepeatItem<OrbitTimelineItemModel>) => {
          ListItem() {
            OrbitScopedTimelineModelCard({
              item: ri.item,
              renderMarkdown: this.renderMarkdown,
              hostId: this.hostId,
              agentId: this.agentId,
              cwd: this.cwd
            })
          }
        })
        .key((item: OrbitTimelineItemModel): string => item.itemKey)
        .virtualScroll({ totalCount: this.flatItems.length })
    }
    .cachedCount(6)
    .width('100%')
    .layoutWeight(1)
    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.None)
    .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
  }
}

/**
 * Individual Subagent inspector tab (`kind === 'subagent'` and not a Crew overview tab).
 * Strictly isolated by target identity (`scopeKey`, `tabId`, `hostId`, `childAgentId`, `providerSubagentId`):
 * - Managed child subagents subscribe ONCE per target identity and observe `boundSession.commitRevision`
 *   directly (zero duplicate in-flight fetches, zero stale copies, zero re-opening on unrelated revisions).
 * - Provider-native subagents subscribe ONCE using direct parent `(directParentHostId, directParentAgentId)`
 *   and parse the real `Vec<ProviderSubagentEvent>` JSON array.
 */
@ComponentV2
export struct OrbitScopedSubagentTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private boundSession: OrbitStageSession | null = null;
  @Local private providerItems: TimelineItemDto[] = [];
  @Local private steerText: string = '';

  private loadSeq: number = 0;
  private lastTargetKey: string = '';
  @Local private store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.rebindToCurrentTarget();
  }

  @Monitor('tab', 'scopeKey')
  onTargetChanged(_mon: IMonitor): void {
    const nextKey = this.computeTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.rebindToCurrentTarget();
    }
  }

  @Monitor('store.providerSubagentRevision')
  onProviderSubagentRevisionChanged(_mon: IMonitor): void {
    if (this.effectiveChildAgentId === null && this.effectiveProviderSubagentId !== null) {
      this.reloadProviderItems(false);
    }
  }

  private get effectiveChildAgentId(): string | null {
    if (this.tab.childAgentId !== undefined && this.tab.childAgentId !== null && this.tab.childAgentId.trim().length > 0) {
      return this.tab.childAgentId.trim();
    }
    if (
      (this.tab.providerSubagentId === undefined || this.tab.providerSubagentId === null || this.tab.providerSubagentId.trim().length === 0) &&
      this.tab.agentId !== null &&
      this.tab.agentId.trim().length > 0
    ) {
      return this.tab.agentId.trim();
    }
    return null;
  }

  private get effectiveProviderSubagentId(): string | null {
    if (
      this.tab.providerSubagentId !== undefined &&
      this.tab.providerSubagentId !== null &&
      this.tab.providerSubagentId.trim().length > 0
    ) {
      return this.tab.providerSubagentId.trim();
    }
    return null;
  }

  private get directParentHostId(): string {
    if (
      this.tab.directParentHostId !== undefined &&
      this.tab.directParentHostId !== null &&
      this.tab.directParentHostId.trim().length > 0
    ) {
      return this.tab.directParentHostId.trim();
    }
    if (this.tab.parentHostId !== null && this.tab.parentHostId.trim().length > 0) {
      return this.tab.parentHostId.trim();
    }
    return this.tab.hostId.trim();
  }

  private get directParentAgentId(): string {
    if (
      this.tab.directParentAgentId !== undefined &&
      this.tab.directParentAgentId !== null &&
      this.tab.directParentAgentId.trim().length > 0
    ) {
      return this.tab.directParentAgentId.trim();
    }
    if (this.tab.parentAgentId !== undefined && this.tab.parentAgentId !== null && this.tab.parentAgentId.trim().length > 0) {
      return this.tab.parentAgentId.trim();
    }
    return '';
  }

  private get effectiveScopedCwd(): string {
    const tabCwd = nonBlankPath(this.tab.cwd);
    if (tabCwd.length > 0) {
      return tabCwd;
    }
    if (this.boundSession !== null && this.boundSession.agent !== null) {
      const sessCwd = nonBlankPath(this.boundSession.agent.cwd);
      if (sessCwd.length > 0) {
        return sessCwd;
      }
    }
    const childId = this.effectiveChildAgentId;
    if (childId !== null && this.tab.hostId.trim().length > 0) {
      const card = this.store.findAgentCardOnHost(this.tab.hostId.trim(), childId);
      if (card !== null && nonBlankPath(card.cwd).length > 0) {
        return nonBlankPath(card.cwd);
      }
    }
    if (this.directParentHostId.length > 0 && this.directParentAgentId.length > 0) {
      const parentCard = this.store.findAgentCardOnHost(this.directParentHostId, this.directParentAgentId);
      if (parentCard !== null && nonBlankPath(parentCard.cwd).length > 0) {
        return nonBlankPath(parentCard.cwd);
      }
    }
    return '';
  }

  private computeTargetKey(): string {
    return encodeSidePanelKeyTuple([
      'subagent',
      this.scopeKey,
      this.tab.tabId,
      this.tab.hostId,
      this.effectiveChildAgentId ?? '',
      this.effectiveProviderSubagentId ?? '',
      this.directParentHostId,
      this.directParentAgentId
    ]);
  }

  private rebindToCurrentTarget(): void {
    // Always increment generation FIRST and clear transient input/content before any early return (P1-1).
    this.loadSeq += 1;
    this.lastTargetKey = this.computeTargetKey();
    this.steerText = '';
    this.boundSession = null;
    this.providerItems = [];

    const childId = this.effectiveChildAgentId;
    if (childId !== null && this.tab.hostId.trim().length > 0) {
      this.boundSession = this.store.bindScopedManagedSession(this.tab.hostId.trim(), childId);
      return;
    }
    if (this.effectiveProviderSubagentId !== null) {
      this.reloadProviderItems(true);
    }
  }

  private reloadProviderItems(subscribe: boolean): void {
    const provId = this.effectiveProviderSubagentId;
    if (provId === null || this.directParentHostId.length === 0 || this.directParentAgentId.length === 0) {
      this.providerItems = [];
      return;
    }
    this.providerItems = this.store.loadScopedProviderSubagentTimeline(
      this.directParentHostId,
      this.directParentAgentId,
      provId,
      subscribe
    );
  }

  @Computed
  get displayedEventCount(): number {
    if (this.boundSession !== null) {
      const _commit = this.boundSession.commitRevision;
      if (_commit < 0) {
        return 0;
      }
      return countSessionRenderedItems(this.boundSession);
    }
    return this.providerItems.length;
  }

  private manualRefresh(): void {
    if (this.boundSession !== null) {
      this.store.stageStore.fetchIncremental(this.boundSession, 24).catch((_err: Object) => {
        // Handled by OrbitStageStore
      });
    } else if (this.effectiveProviderSubagentId !== null) {
      this.reloadProviderItems(true);
    }
  }

  private submitSteer(): void {
    const childId = this.effectiveChildAgentId;
    const targetHost = this.tab.hostId.trim();
    const clean = this.steerText.trim();
    if (childId === null || clean.length === 0 || targetHost.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    if (this.store.steerScopedAgent(targetHost, childId, clean)) {
      this.steerText = '';
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          if (!this.compactSheetMode) {
            Text(this.tab.title)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text($r('app.string.subagent_events_meta', this.displayedEventCount, resolveFriendlyHostLabel(this.store, this.tab.hostId)))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.subagent_refresh_a11y'))
        .onClick(() => {
          this.manualRefresh();
        })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      if (this.displayedEventCount === 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          OrbitIcon({
            icon: $r('app.media.ic_lucide_users'),
            iconSize: 26,
            iconColor: this.store.palette.fgMuted
          })
          Text($r('app.string.subagent_empty_events'))
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else if (this.boundSession !== null) {
        OrbitScopedStageTurnList({
          session: this.boundSession,
          renderMarkdown: true,
          hostId: this.tab.hostId,
          agentId: this.effectiveChildAgentId ?? (this.tab.agentId ?? ''),
          cwd: this.effectiveScopedCwd
        })
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          ForEach(
            this.providerItems,
            (item: TimelineItemDto) => {
              ListItem() {
                Column({ space: OrbitTokens.SPACE_XS }) {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Text(timelineItemTypeResource(item.item_type))
                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                    Blank()
                    Text(`#${item.seq}`)
                      .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                  }
                  .width('100%')

                  if (item.item_type === 'assistant_message' || item.item_type === 'agent_message') {
                    RichMarkdownView({
                      blocks: (item.blocks !== undefined && item.blocks.length > 0)
                        ? item.blocks
                        : this.store.parseMarkdownBlocksForPreview(item.text ?? ''),
                      fallbackText: item.text ?? '',
                      hostId: this.effectiveProviderSubagentId !== null
                        ? this.directParentHostId
                        : this.tab.hostId,
                      cwd: this.effectiveScopedCwd
                    })
                  } else {
                    Text(summarizeScopedItem(item))
                      .attributeModifier(
                        item.item_type === 'tool_call'
                          ? orbitTextMono(this.store.palette.fgPrimary)
                          : orbitTextBody(this.store.palette.fgPrimary)
                      )
                      .width('100%')
                      .copyOption(CopyOptions.LocalDevice)
                  }
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_MD)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
              }
            },
            (item: TimelineItemDto, idx: number): string =>
              `sub_ev_${this.lastTargetKey}_${item.item_type}_${item.seq}_${idx}_${orbitTextHashSig(summarizeScopedItem(item))}`
          )
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }

      if (this.effectiveChildAgentId !== null) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          TextInput({ placeholder: $r('app.string.subagent_steer_placeholder'), text: this.steerText })
            .attributeModifier(
              orbitInputSubhead(
                this.store.palette.fgPrimary,
                this.store.palette.fgMuted,
                this.store.palette.recessed
              )
            )
            .height(OrbitTokens.HIT_COMPACT)
            .borderRadius(OrbitTokens.RADIUS_XL)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .layoutWeight(1)
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string) => {
              this.steerText = val;
            })
            .onSubmit(() => {
              this.submitSteer();
            })

          Button($r('app.string.subagent_steer_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
            .height(OrbitTokens.HIT_COMPACT)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .enabled(this.steerText.trim().length > 0)
            .onClick(() => {
              this.submitSteer();
            })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}

/**
 * Sibling Peer inspector tab (`kind === 'peer'`).
 * Strictly isolated by target identity (`scopeKey`, `tabId`, `hostId`, `agentId`):
 * - Clears draft & rebinds session cleanly on switch (P1-1).
 * - Subscribes once and observes `boundSession.commitRevision` (P1-4).
 */
@ComponentV2
export struct OrbitScopedPeerTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private boundSession: OrbitStageSession | null = null;
  @Local private draftMsg: string = '';

  private loadSeq: number = 0;
  private lastTargetKey: string = '';
  @Local private store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.rebindPeer();
  }

  @Monitor('tab', 'scopeKey')
  onTargetChanged(_mon: IMonitor): void {
    const nextKey = this.computeTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.rebindPeer();
    }
  }

  private computeTargetKey(): string {
    return encodeSidePanelKeyTuple(['peer', this.scopeKey, this.tab.tabId, this.tab.hostId, this.tab.agentId ?? '']);
  }

  private get effectiveScopedCwd(): string {
    const tabCwd = nonBlankPath(this.tab.cwd);
    if (tabCwd.length > 0) {
      return tabCwd;
    }
    if (this.boundSession !== null && this.boundSession.agent !== null) {
      const sessCwd = nonBlankPath(this.boundSession.agent.cwd);
      if (sessCwd.length > 0) {
        return sessCwd;
      }
    }
    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (host.length > 0 && agent.length > 0) {
      const card = this.store.findAgentCardOnHost(host, agent);
      if (card !== null && nonBlankPath(card.cwd).length > 0) {
        return nonBlankPath(card.cwd);
      }
    }
    return '';
  }

  private rebindPeer(): void {
    // Increment generation FIRST and clear stale draft & session before early return (P1-1).
    this.loadSeq += 1;
    this.lastTargetKey = this.computeTargetKey();
    this.draftMsg = '';
    this.boundSession = null;

    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (host.length === 0 || agent.length === 0) {
      return;
    }
    this.boundSession = this.store.bindScopedManagedSession(host, agent);
  }

  @Computed
  get displayedEventCount(): number {
    if (this.boundSession === null) {
      return 0;
    }
    const _commit = this.boundSession.commitRevision;
    if (_commit < 0) {
      return 0;
    }
    return countSessionRenderedItems(this.boundSession);
  }

  private sendToPeer(): void {
    const clean = this.draftMsg.trim();
    const targetHost = this.tab.hostId.trim();
    const targetAgent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (clean.length === 0 || targetHost.length === 0 || targetAgent.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    if (this.store.steerScopedAgent(targetHost, targetAgent, clean)) {
      this.draftMsg = '';
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          if (!this.compactSheetMode) {
            Text(this.tab.title)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text($r('app.string.peer_header_meta', resolveFriendlyHostLabel(this.store, this.tab.hostId)))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.tab.agentId !== null && this.tab.agentId.length > 0) {
          Button($r('app.string.peer_focus_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              if (this.tab.agentId !== null && this.tab.hostId.length > 0) {
                this.store.openSessionFromDeepLink(this.tab.hostId, this.tab.agentId, '');
              }
            })
        }
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      if (this.displayedEventCount === 0 || this.boundSession === null) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          Text($r('app.string.peer_empty_messages'))
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else {
        OrbitScopedStageTurnList({
          session: this.boundSession,
          renderMarkdown: true,
          hostId: this.tab.hostId,
          agentId: this.tab.agentId ?? '',
          cwd: this.effectiveScopedCwd
        })
      }

      Row({ space: OrbitTokens.SPACE_XS }) {
        TextInput({ placeholder: $r('app.string.peer_message_placeholder'), text: this.draftMsg })
          .attributeModifier(
            orbitInputSubhead(
              this.store.palette.fgPrimary,
              this.store.palette.fgMuted,
              this.store.palette.recessed
            )
          )
          .height(OrbitTokens.HIT_COMPACT)
          .borderRadius(OrbitTokens.RADIUS_XL)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .layoutWeight(1)
          .onFocus(() => {
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur(() => {
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string) => {
            this.draftMsg = val;
          })
          .onSubmit(() => {
            this.sendToPeer();
          })

        Button($r('app.string.action_send'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
          .height(OrbitTokens.HIT_COMPACT)
          .padding({ left: 14, right: 14 })
          .enabled(this.draftMsg.trim().length > 0)
          .onClick(() => {
            this.sendToPeer();
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}

/**
 * Host-scoped Briefing tab (`kind === 'briefing'`).
 * Strictly consumes `tab.hostId` / `tab.agentId` via `getScopedBriefing` (P1-5),
 * separating panel tab semantics cleanly from the full-fleet `PersonalOverviewView`.
 */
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
  @Local private paStore: OrbitPersonalAgentStore = orbitRuntime().personalAgentStore;

  private loadSeq: number = 0;

  aboutToAppear(): void {
    this.store.refreshPersonalAgentBriefing(false);
    this.refreshScopedBriefing();
  }

  @Monitor('tab', 'scopeKey', 'store.panelDataRevision', 'fleetStore.fleetRevision', 'paStore.briefing')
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
  get hostHeaderLabel(): string {
    if (this.scopedBriefing !== null && this.scopedBriefing.hosts.length > 0) {
      const name = this.scopedBriefing.hosts[0].name.trim();
      if (name.length > 0) {
        return name;
      }
    }
    return resolveFriendlyHostLabel(this.store, this.boundHostId);
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          if (!this.compactSheetMode) {
            Text($r('app.string.briefing_tab_header', this.hostHeaderLabel))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else {
            Text(this.hostHeaderLabel)
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text(
            $r(
              'app.string.briefing_tab_counts',
              this.scopedDecisions.length,
              this.scopedBriefing?.counts.running ?? 0,
              this.scopedBriefing?.counts.done_recent ?? 0
            )
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.action_refresh'))
        .onClick(() => {
          this.store.refreshPersonalAgentBriefing(true);
          this.refreshScopedBriefing();
        })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      if (this.scopedDecisions.length === 0 && this.scopedWorkers.length === 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          OrbitIcon({
            icon: $r('app.media.ic_lucide_circle_check'),
            iconSize: 26,
            iconColor: this.store.palette.statusDirect
          })
          Text($r('app.string.briefing_tab_all_clear'))
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
            .textAlign(TextAlign.Center)
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          if (this.scopedDecisions.length > 0) {
            ForEach(
              this.scopedDecisions,
              (item: BriefingDecisionDto) => {
                ListItem() {
                  Column({ space: OrbitTokens.SPACE_XS }) {
                    Text(item.agent_title.length > 0 ? item.agent_title : item.kind)
                      .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${item.host_name} · ${item.summary}`)
                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
                  .alignItems(HorizontalAlign.Start)
                  .onClick(() => {
                    if (
                      item.host_id === this.boundHostId &&
                      (this.boundAgentId.length === 0 || item.agent_id === this.boundAgentId)
                    ) {
                      this.store.openSessionFromDeepLink(item.host_id, item.agent_id, 'permission_required');
                    }
                  })
                }
              },
              (item: BriefingDecisionDto): string => `sb_dec_${this.boundHostId}_${item.key}`
            )
          }

          if (this.scopedWorkers.length > 0) {
            ListItem() {
              Text($r('app.string.briefing_tab_workers_section', this.scopedWorkers.length))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                .padding({ top: this.scopedDecisions.length > 0 ? OrbitTokens.SPACE_XS : 0 })
            }
            ForEach(
              this.scopedWorkers,
              (worker: BriefingWorkerDto) => {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row()
                      .width(8)
                      .height(8)
                      .borderRadius(4)
                      .backgroundColor(
                        worker.state === 'running'
                          ? this.store.palette.accentPrimary
                          : (worker.state === 'awaiting'
                            ? this.store.palette.statusWarning
                            : (worker.state === 'error'
                              ? this.store.palette.statusDanger
                              : this.store.palette.statusDirect))
                      )
                    Column({ space: 2 }) {
                      Text(worker.title.trim().length > 0 ? worker.title.trim() : worker.agent_id)
                        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      if (worker.step_preview.trim().length > 0 || worker.host_name.trim().length > 0) {
                        Text(
                          worker.step_preview.trim().length > 0
                            ? `${worker.host_name} · ${worker.step_preview.trim()}`
                            : worker.host_name
                        )
                          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
                  .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
                  .alignItems(VerticalAlign.Center)
                  .onClick(() => {
                    this.store.openSessionFromDeepLink(worker.host_id, worker.agent_id, '');
                  })
                }
              },
              (worker: BriefingWorkerDto): string => `sb_wrk_${worker.host_id}_${worker.agent_id}_${worker.state}`
            )
          }
        }
        .width('100%')
        .layoutWeight(1)
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}
