import {
  resolveScopedCwd,
  resolveSubagentActualHostId
} from '../../model/OrbitTypes';
import {
  mapAgentCardToListStatus,
  mapManagedSubagentCardStatus,
  resolveAgentListStatusResource
} from '../../model/OrbitAgentDisplayModel';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextBody
} from '../../theme/OrbitTokens';
import { OrbitSheetHeader, OrbitSpinner } from '../common/OrbitCommonControls';
import { OrbitSubagentAvatar } from '../common/OrbitSubagentAvatar';
import { StageScopedRowsList } from '../stage/StageRowViews';

/**
 * Legacy modal sheet wrapper aligned with `OrbitScopedSubagentTabView` so even standalone sheet
 * callers render the exact same `StageScopedRowsList` / `StageRowItemView` conversation stream
 * as `StreamStage` (zero duplicated raw event card layout).
 */
@ComponentV2
export struct SubagentTimelineSheet {
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  @Local private boundSession: OrbitStageSession | null = null;
  private pinnedSessionKey: string = '';
  private isAlive: boolean = false;
  private activeRunningTickKey: string = '';

  aboutToAppear(): void {
    this.isAlive = true;
    this.rebindSession();
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.clearRunningTickRegistration();
    this.unpinCurrentSession();
  }

  @Monitor('store.inspectedSubagentId', 'fleetStore.selectedHostId')
  onInspectedTargetChanged(_mon: IMonitor): void {
    this.rebindSession();
  }

  @Monitor('isSubagentGenerating')
  onRunningStateChanged(_mon: IMonitor): void {
    this.syncRunningTickRegistration();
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
    const hostId = this.fleetStore.selectedHostId.trim();
    const agentId = this.store.inspectedSubagentId.trim();
    const nextKey = (hostId.length > 0 && agentId.length > 0)
      ? `subagent_sheet:${hostId}:${agentId}`
      : '';
    const isRunning = this.isSubagentGenerating;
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

  private unpinCurrentSession(): void {
    if (this.pinnedSessionKey.length > 0) {
      this.store.stageStore.unpinSession(this.pinnedSessionKey);
      this.pinnedSessionKey = '';
    }
  }

  private rebindSession(): void {
    this.unpinCurrentSession();
    const hostId = this.fleetStore.selectedHostId.trim();
    const agentId = this.store.inspectedSubagentId.trim();
    if (hostId.length > 0 && agentId.length > 0) {
      const session = this.store.bindScopedManagedSession(hostId, agentId);
      this.boundSession = session;
      if (session !== null) {
        this.pinnedSessionKey = session.key;
        this.store.stageStore.pinSession(session.key);
      }
    } else {
      this.boundSession = null;
    }
    this.syncRunningTickRegistration();
  }

  @Computed
  get hasRows(): boolean {
    if (this.boundSession === null) {
      return false;
    }
    const _rev = this.boundSession.commitRevision;
    return _rev >= 0 && this.boundSession.stageRows.length > 0;
  }

  @Computed
  get isSubagentGenerating(): boolean {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return false;
    }
    const hostId = this.fleetStore.selectedHostId.trim();
    const agentId = this.store.inspectedSubagentId.trim();
    const card = (hostId.length > 0 && agentId.length > 0)
      ? (this.store.findAgentCardOnHost(hostId, agentId) ?? this.boundSession?.agent ?? null)
      : null;
    return card !== null && mapAgentCardToListStatus(card) === 'running';
  }

  @Computed
  get resolvedSubagentStatus(): string {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return 'idle';
    }
    const hostId = this.fleetStore.selectedHostId.trim();
    const agentId = this.store.inspectedSubagentId.trim();
    const card = (hostId.length > 0 && agentId.length > 0)
      ? (this.store.findAgentCardOnHost(hostId, agentId) ?? this.boundSession?.agent ?? null)
      : null;
    return card !== null ? mapManagedSubagentCardStatus(card, true) : 'idle';
  }

  @Computed
  get resolvedAvatarCharacterId(): string {
    const _rev = this.store.stageStore.activeAuxRevision + this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return '';
    }
    const hostId = this.fleetStore.selectedHostId.trim();
    const agentId = this.store.inspectedSubagentId.trim();
    const activeSession = this.store.stageStore.activeSession;
    const activeSubs = activeSession?.insights?.subagents;
    if (agentId.length === 0 || activeSession === null || activeSubs === undefined) {
      return '';
    }
    const activeHostId = activeSession.hostId.trim();
    for (let i = 0; i < activeSubs.length; i += 1) {
      const sub = activeSubs[i];
      if (
        sub.child_agent_id !== null &&
        sub.child_agent_id.trim() === agentId &&
        (hostId.length === 0 || resolveSubagentActualHostId(sub, activeHostId) === hostId)
      ) {
        return (sub.avatar_slug ?? '').trim();
      }
    }
    return '';
  }

  @Computed
  get isTimelineLoading(): boolean {
    return this.isSubagentGenerating || (this.boundSession !== null && this.boundSession.revision === 0);
  }

  @Builder
  private renderLeadingAvatar() {
    OrbitSubagentAvatar({
      characterId: this.resolvedAvatarCharacterId,
      seedKey: this.store.inspectedSubagentId.trim().length > 0
        ? this.store.inspectedSubagentId.trim()
        : (this.store.inspectedSubagentTitle.trim().length > 0 ? this.store.inspectedSubagentTitle.trim() : 'subagent'),
      status: this.resolvedSubagentStatus,
      avatarSize: 28,
      showStatusBadge: true,
      cutoutColor: ORBIT_COLOR.canvas
    })
      .accessibilityDescription(resolveAgentListStatusResource(this.resolvedSubagentStatus))
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: this.store.inspectedSubagentTitle.length > 0
          ? this.store.inspectedSubagentTitle
          : $r('app.string.subagent_default_role'),
        subtitle: this.store.inspectedSubagentId,
        leadingContent: (): void => {
          this.renderLeadingAvatar();
        },
        onClose: (): void => {
          this.store.showSubagentSheet = false;
        }
      })

      if (this.boundSession === null || !this.hasRows) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          if (this.isTimelineLoading) {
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
            this.isSubagentGenerating
              ? $r('app.string.stage_working')
              : (this.isTimelineLoading
                ? $r('app.string.common_loading')
                : $r('app.string.subagent_empty_events'))
          )
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            .textAlign(TextAlign.Center)
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        .alignItems(HorizontalAlign.Center)
      } else {
        Column() {
          StageScopedRowsList({
            session: this.boundSession,
            scopeKey: `sheet:${this.fleetStore.selectedHostId}:${this.store.inspectedSubagentId}`,
            hostId: this.fleetStore.selectedHostId.trim(),
            agentId: this.store.inspectedSubagentId.trim(),
            cwd: resolveScopedCwd(
              this.fleetStore.selectedHostId,
              this.boundSession.agent?.cwd,
              this.fleetStore.selectedHostId,
              this.store.activeCwd
            ),
            isGenerating: this.isSubagentGenerating,
            bottomInsetVp: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp),
            inSheet: true,
            jumpButtonBottomOffsetVp: Math.max(
              OrbitTokens.SPACE_MD,
              this.store.safeBottomVp + OrbitTokens.SPACE_XS
            )
          })
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
