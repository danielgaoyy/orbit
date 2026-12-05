import { resolveScopedCwd } from '../../model/OrbitTypes';
import { mapAgentCardToListStatus } from '../../model/OrbitAgentDisplayModel';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import {
  OrbitTokens,
  orbitTextBody
} from '../../theme/OrbitTokens';
import { OrbitIcon, OrbitSheetHeader } from '../common/OrbitCommonControls';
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

  aboutToAppear(): void {
    this.rebindSession();
  }

  aboutToDisappear(): void {
    this.unpinCurrentSession();
  }

  @Monitor('store.inspectedSubagentId', 'fleetStore.selectedHostId')
  onInspectedTargetChanged(_mon: IMonitor): void {
    this.rebindSession();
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
    if (hostId.length === 0 || agentId.length === 0) {
      this.boundSession = null;
      return;
    }
    const session = this.store.bindScopedManagedSession(hostId, agentId);
    this.boundSession = session;
    if (session !== null) {
      this.pinnedSessionKey = session.key;
      this.store.stageStore.pinSession(session.key);
    }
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

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: this.store.inspectedSubagentTitle.length > 0
          ? this.store.inspectedSubagentTitle
          : $r('app.string.subagent_default_role'),
        subtitle: this.store.inspectedSubagentId,
        onClose: () => {
          this.store.showSubagentSheet = false;
        }
      })

      if (this.boundSession === null || this.boundSession.stageRows.length === 0) {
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
            bottomInsetVp: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
          })
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}
