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
import { StageScopedRowsList } from '../stage/StageScopedRowsList';
import { StickyDecisionDock } from '../stage/StickyDecisionDock';

import {
  MANAGED_SUBAGENT_HYDRATION_TIMEOUT_MS,
  SCOPED_STEER_INPUT_MOD,
  SUBAGENT_SPINNER_DELAY_MS,
  computeScopedGateMaxCardHeightVp,
  resolveFriendlyHostLabel,
  resolveSubagentRevealTransition,
  syncManagedSessionActiveTurn
} from './OrbitScopedAgentTabHelpers';

@ComponentV2
export struct OrbitScopedPeerTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private boundSession: OrbitStageSession | null = null;
  @Local private awaitingPeerCatchup: boolean = false;
  @Local private showPeerHydrationSpinner: boolean = false;
  @Local private shouldAnimatePeerReveal: boolean = false;
  @Local private draftMsg: string = '';
  @Local private sendingPeerMessage: boolean = false;
  @Local private currentTargetKey: string = '';

  private loadSeq: number = 0;
  private lastTargetKey: string = '';
  private pinnedSessionKey: string = '';
  private peerHydrationTimerId: number = -1;
  private peerSpinnerTimerId: number = -1;
  private isAlive: boolean = false;
  private activeRunningTickKey: string = '';
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  aboutToAppear(): void {
    this.isAlive = true;
    this.rebindPeer();
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.clearPeerHydrationWait();
    this.clearRunningTickRegistration();
    this.store.shellStore.setTextInputFocused(false);
    this.unpinPeerSession();
  }

  private clearPeerHydrationWait(): void {
    if (this.peerHydrationTimerId !== -1) {
      clearTimeout(this.peerHydrationTimerId);
      this.peerHydrationTimerId = -1;
    }
    if (this.peerSpinnerTimerId !== -1) {
      clearTimeout(this.peerSpinnerTimerId);
      this.peerSpinnerTimerId = -1;
    }
    if (this.awaitingPeerCatchup) {
      this.awaitingPeerCatchup = false;
    }
    if (this.showPeerHydrationSpinner) {
      this.showPeerHydrationSpinner = false;
    }
  }

  private beginPeerHydrationWait(expectedSeq: number): void {
    this.clearPeerHydrationWait();
    this.awaitingPeerCatchup = true;
    this.shouldAnimatePeerReveal = true;
    this.peerSpinnerTimerId = setTimeout((): void => {
      this.peerSpinnerTimerId = -1;
      if (this.isAlive && this.loadSeq === expectedSeq && this.awaitingPeerCatchup) {
        this.showPeerHydrationSpinner = true;
      }
    }, SUBAGENT_SPINNER_DELAY_MS);
    this.peerHydrationTimerId = setTimeout((): void => {
      this.peerHydrationTimerId = -1;
      if (this.isAlive && this.loadSeq === expectedSeq) {
        this.clearPeerHydrationWait();
      }
    }, MANAGED_SUBAGENT_HYDRATION_TIMEOUT_MS);
  }

  private reconcilePeerHydrationState(card: AgentCardDto | null): void {
    const sess = this.boundSession;
    if (sess === null || sess.stageRows.length > 0) {
      this.clearPeerHydrationWait();
      return;
    }
    const isOnline = this.store.isHostOnlineForHydration(this.tab.hostId.trim());
    const expectsRemoteRows = isOnline && card !== null && card.latest_seq > 0;
    if (this.awaitingPeerCatchup && sess.revision > 0 && !expectsRemoteRows) {
      this.clearPeerHydrationWait();
    }
  }

  private clearRunningTickRegistration(): void {
    if (this.activeRunningTickKey.length > 0) {
      this.store.setScopedRunningTickActive(this.activeRunningTickKey, false);
      this.activeRunningTickKey = '';
    }
  }

  private syncRunningTickRegistration(): void {
    if (!this.isAlive) {
      this.clearRunningTickRegistration();
      return;
    }
    const nextKey = this.currentTargetKey.trim().length > 0
      ? `peer_tab:${this.currentTargetKey}`
      : '';
    const isRunning = this.isPeerRunning;
    if (this.activeRunningTickKey.length > 0 && this.activeRunningTickKey !== nextKey) {
      this.store.setScopedRunningTickActive(this.activeRunningTickKey, false);
      this.activeRunningTickKey = '';
    }
    if (nextKey.length === 0) {
      return;
    }
    this.store.setScopedRunningTickActive(nextKey, isRunning);
    this.activeRunningTickKey = isRunning ? nextKey : '';
  }

  @Monitor('isPeerRunning', 'currentTargetKey')
  onPeerRunningTickChanged(_mon: IMonitor): void {
    this.syncRunningTickRegistration();
  }

  private unpinPeerSession(): void {
    if (this.pinnedSessionKey.length > 0) {
      this.store.stageStore.unpinSession(this.pinnedSessionKey);
      this.pinnedSessionKey = '';
    }
  }

  @Monitor('tab', 'scopeKey')
  onTargetChanged(_mon: IMonitor): void {
    const nextKey = this.computeTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.rebindPeer();
    }
  }

  @Computed
  get boundSessionCommitKey(): string {
    if (this.boundSession === null) {
      return '';
    }
    return `${this.boundSession.key}:${this.boundSession.revision}:${this.boundSession.commitRevision}`;
  }

  @Monitor('fleetStore.hostDetailRevision', 'boundSessionCommitKey')
  onPeerStateChanged(_mon: IMonitor): void {
    if (this.boundSession !== null) {
      const card = this.peerAgentCard;
      syncManagedSessionActiveTurn(this.boundSession, card);
      this.reconcilePeerHydrationState(card);
    }
  }

  private computeTargetKey(): string {
    return encodeSidePanelKeyTuple(['peer', this.scopeKey, this.tab.tabId, this.tab.hostId, this.tab.agentId ?? '']);
  }

  private get peerAgentCard(): AgentCardDto | null {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return null;
    }
    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (host.length === 0 || agent.length === 0) {
      return null;
    }
    return this.store.findAgentCardOnHost(host, agent) ?? this.boundSession?.agent ?? null;
  }

  @Computed
  get peerHostLabel(): string {
    const _rev = this.fleetStore.fleetRevision;
    if (_rev < 0) {
      return this.tab.hostId.trim();
    }
    return resolveFriendlyHostLabel(this.store, this.tab.hostId);
  }

  @Computed
  get effectiveScopedCwd(): string {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return '';
    }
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
    const card = this.peerAgentCard;
    if (card !== null && nonBlankPath(card.cwd).length > 0) {
      return nonBlankPath(card.cwd);
    }
    return '';
  }

  private rebindPeer(): void {
    // Increment generation FIRST and clear stale draft & session before early return (P1-1).
    this.loadSeq += 1;
    this.clearPeerHydrationWait();
    this.shouldAnimatePeerReveal = false;
    this.unpinPeerSession();
    const nextTargetKey = this.computeTargetKey();
    this.lastTargetKey = nextTargetKey;
    this.currentTargetKey = nextTargetKey;
    if (this.draftMsg.length > 0) {
      this.store.shellStore.setTextInputFocused(false);
    }
    this.draftMsg = '';
    this.boundSession = null;

    const host = this.tab.hostId.trim();
    const agent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (host.length > 0 && agent.length > 0) {
      const bound = this.store.bindScopedManagedSession(host, agent);
      this.boundSession = bound;
      if (bound !== null) {
        this.pinnedSessionKey = bound.key;
        const card = this.peerAgentCard;
        if (
          bound.stageRows.length === 0 &&
          this.store.isHostOnlineForHydration(host) &&
          (bound.revision === 0 || (card !== null && card.latest_seq > 0))
        ) {
          this.beginPeerHydrationWait(this.loadSeq);
        }
        this.store.stageStore.pinSession(bound.key);
      }
      syncManagedSessionActiveTurn(this.boundSession, this.peerAgentCard);
    }
    this.syncRunningTickRegistration();
  }

  @Computed
  get hasPeerRows(): boolean {
    if (this.boundSession === null) {
      return false;
    }
    return this.boundSession.hasStageRows;
  }

  @Computed
  get isPeerRunning(): boolean {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return false;
    }
    const card = this.peerAgentCard;
    return card !== null && mapAgentCardToListStatus(card) === 'running';
  }

  @Computed
  get isPeerTimelineLoading(): boolean {
    return this.isPeerRunning || (this.boundSession !== null && this.boundSession.revision === 0);
  }

  private scopedGateMaxCardHeightVp(): number {
    return computeScopedGateMaxCardHeightVp(
      this.store.windowHeightVp,
      this.store.safeTopVp,
      this.store.safeBottomVp,
      this.store.keyboardHeightVp,
      this.compactSheetMode,
      true
    );
  }

  private async sendToPeer(): Promise<void> {
    const draft = this.draftMsg;
    const clean = draft.trim();
    const targetHost = this.tab.hostId.trim();
    const targetAgent = this.tab.agentId !== null ? this.tab.agentId.trim() : '';
    if (this.sendingPeerMessage || clean.length === 0 || targetHost.length === 0 || targetAgent.length === 0) {
      return;
    }
    const seq = this.loadSeq;
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.shellStore.setTextInputFocused(false);
    this.sendingPeerMessage = true;
    try {
      await this.store.steerScopedAgent(targetHost, targetAgent, clean);
      if (this.isAlive && seq === this.loadSeq) {
        if (this.draftMsg === draft) {
          this.draftMsg = '';
        }
        this.store.showToastResource($r('app.string.peer_message_sent'), false);
        this.store.triggerHapticPreset('action');
      }
    } catch (err) {
      if (this.isAlive && seq === this.loadSeq) {
        this.store.showToastResource($r('app.string.peer_message_failed'), true, (err as Error).message);
      }
    } finally {
      this.sendingPeerMessage = false;
    }
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (!this.compactSheetMode) {
            Text(this.tab.title)
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text($r('app.string.peer_header_meta', this.peerHostLabel))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .ellipsisMode(EllipsisMode.CENTER)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.tab.agentId !== null && this.tab.agentId.length > 0) {
          Button($r('app.string.peer_focus_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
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
              if (this.tab.agentId !== null && this.tab.hostId.length > 0) {
                this.store.triggerHapticPreset('selection');
                this.store.openSessionFromDeepLink(this.tab.hostId, this.tab.agentId, '');
              }
            })
        }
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

      if (!this.hasPeerRows || this.boundSession === null) {
        if (this.awaitingPeerCatchup) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            if (this.showPeerHydrationSpinner) {
              Blank()
              OrbitSpinner({ spinnerSize: 18, tone: 'muted' })
              Text(
                this.isPeerRunning
                  ? $r('app.string.stage_working')
                  : $r('app.string.common_loading')
              )
                .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
                .textAlign(TextAlign.Center)
              Blank()
            }
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          .alignItems(HorizontalAlign.Center)
        } else {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Blank()
            if (this.isPeerTimelineLoading) {
              OrbitSpinner({ spinnerSize: 18, tone: 'muted' })
            } else {
              SymbolGlyph($r('sys.symbol.person_2'))
                .fontSize(28)
                .minFontScale(1)
                .maxFontScale(1)
                .fontWeight(FontWeight.Normal)
                .fontColor([ORBIT_COLOR.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .accessibilityLevel('no')
            }
            Text(
              this.isPeerRunning
                ? $r('app.string.stage_working')
                : (this.isPeerTimelineLoading
                  ? $r('app.string.common_loading')
                  : $r('app.string.peer_empty_messages'))
            )
              .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
              .textAlign(TextAlign.Center)
            Blank()
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          .alignItems(HorizontalAlign.Center)
        }
      } else {
        Column() {
          StageScopedRowsList({
            session: this.boundSession,
            scopeKey: this.currentTargetKey,
            hostId: this.tab.hostId.trim(),
            agentId: this.tab.agentId !== null ? this.tab.agentId.trim() : '',
            cwd: this.effectiveScopedCwd,
            isGenerating: this.isPeerRunning,
            bottomInsetVp: OrbitTokens.SPACE_MD,
            inSheet: this.compactSheetMode
          })
        }
        .width('100%')
        .layoutWeight(1)
        .transition(
          resolveSubagentRevealTransition(
            this.shouldAnimatePeerReveal && !this.store.shellStore.reducedMotion
          )
        )
      }

      if (this.boundSession !== null && this.tab.agentId !== null && this.tab.agentId.trim().length > 0) {
        PlanReviewCard({
          scopedSession: this.boundSession,
          scopedHostId: this.tab.hostId.trim(),
          scopedAgentId: this.tab.agentId.trim(),
          scopedCwd: this.effectiveScopedCwd,
          maxCardHeightVp: this.scopedGateMaxCardHeightVp()
        })
        if (this.boundSession.pendingPlanApproval === null) {
          StickyDecisionDock({
            scopedSession: this.boundSession,
            scopedHostId: this.tab.hostId.trim(),
            scopedAgentId: this.tab.agentId.trim(),
            scopedCwd: this.effectiveScopedCwd,
            maxCardHeightVp: this.scopedGateMaxCardHeightVp()
          })
        }
      }

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .width('100%')

      Row({ space: OrbitTokens.SPACE_XS }) {
        TextInput({ placeholder: $r('app.string.peer_message_placeholder'), text: this.draftMsg })
          .attributeModifier(SCOPED_STEER_INPUT_MOD)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .borderRadius(OrbitTokens.RADIUS_XL)
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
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
            this.draftMsg = val;
          })
          .enterKeyType(EnterKeyType.Send)
          .onSubmit((): void => {
            void this.sendToPeer();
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
          .enabled(!this.sendingPeerMessage && this.draftMsg.trim().length > 0)
          .flexShrink(0)
          .onClick((): void => {
            void this.sendToPeer();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({
        left: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        right: this.compactSheetMode ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_XS,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_SM
          : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}

/**
 * Host-scoped Briefing tab (`kind === 'briefing'`).
 * Strictly consumes `tab.hostId` / `tab.agentId` via `getScopedBriefing` (P1-5),
 * separating panel tab semantics cleanly from the full-fleet `PersonalOverviewView`.
 */
