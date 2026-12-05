import {
  SessionSubagentEntryDto,
  isSubagentActiveStatus
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextMono
} from '../../theme/OrbitTokens';

const MINI_DOCK_HIT_REGION: Rectangle = {
  x: 0,
  y: -4,
  width: '100%',
  height: OrbitTokens.HIT_COMPACT
};

/**
 * TopBar Crew MiniDock capsule aligned with Desktop's SubagentCrewMiniDock.
 * Displays active/total subagent counts for the bound `(hostId, rootAgentId)` session
 * and opens the Crew management list in the Right Side Panel on tap.
 * Strictly reads observable caches (zero synchronous N-API in `build()` / `@Computed`).
 */
@ComponentV2
export struct SubagentCrewMiniDock {
  @Param hostId: string = '';
  @Param rootAgentId: string = '';

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    if (this.hostId.length > 0) {
      this.store.ensureScopedHostDetailAsync(this.hostId);
    }
  }

  @Monitor('hostId')
  onHostIdChanged(_mon: IMonitor): void {
    if (this.hostId.length > 0) {
      this.store.ensureScopedHostDetailAsync(this.hostId);
    }
  }

  @Computed
  get crewEntries(): SessionSubagentEntryDto[] {
    if (this.hostId.length === 0 || this.rootAgentId.length === 0) {
      return [];
    }
    const sess = this.store.stageStore.getSession(this.hostId, this.rootAgentId);
    const sessAuxRev = sess !== null ? sess.auxRevision : 0;
    const sessTurnKey = sess !== null ? sess.activeTurnKey : '';
    const _rev =
      sessAuxRev +
      this.store.stageStore.activeAuxRevision +
      this.store.panelDataRevision +
      this.store.fleetStore.hostDetailRevision +
      this.store.archivedSubagentKeys.length;
    if (_rev < 0 || sessTurnKey === '\u0000') {
      return [];
    }
    return this.store.getScopedSubagentsForSession(this.hostId, this.rootAgentId);
  }

  @Computed
  get activeCount(): number {
    let count = 0;
    const list = this.crewEntries;
    for (let i = 0; i < list.length; i++) {
      if (isSubagentActiveStatus(list[i].status)) {
        count += 1;
      }
    }
    return count;
  }

  @Computed
  get hasAwaitingApproval(): boolean {
    const list = this.crewEntries;
    for (let i = 0; i < list.length; i++) {
      if (list[i].status.trim().toLowerCase() === 'awaiting_permission') {
        return true;
      }
    }
    return false;
  }

  @Computed
  get statusDotColor(): ResourceColor {
    if (this.hasAwaitingApproval) {
      return ORBIT_COLOR.statusWarning;
    }
    if (this.activeCount > 0) {
      return ORBIT_COLOR.accentPrimary;
    }
    return ORBIT_COLOR.statusDirect;
  }

  @Computed
  get badgeText(): string {
    const total = this.crewEntries.length;
    if (this.activeCount > 0) {
      return `${this.activeCount}/${total}`;
    }
    return `${total}`;
  }

  build() {
    if (this.crewEntries.length > 0) {
      Button({ type: ButtonType.Capsule, stateEffect: true }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(this.statusDotColor)
            .flexShrink(0)

          SymbolGlyph($r('sys.symbol.person_2'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.iconPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
            .accessibilityLevel('no')

          Text(this.badgeText)
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .fontFeature('"tnum" 1')
            .maxLines(1)
        }
        .alignItems(VerticalAlign.Center)
      }
      .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .responseRegion(MINI_DOCK_HIT_REGION)
      .backgroundColor(
        this.hasAwaitingApproval
          ? ORBIT_COLOR.statusWarningSoft
          : ORBIT_COLOR.subtleSurface
      )
      .border({
        width: OrbitTokens.HAIRLINE,
        color: this.hasAwaitingApproval
          ? ORBIT_COLOR.statusWarning
          : ORBIT_COLOR.hairline
      })
      .hoverEffect(HoverEffect.Highlight)
      .accessibilityText($r('app.string.subagent_crew_counts', this.activeCount, this.crewEntries.length))
      .onClick((): void => {
        this.store.openSubagentCrewPanel(this.hostId, this.rootAgentId);
      })
    }
  }
}
