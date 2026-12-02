import {
  AgentCardDto,
  basenameOfPath,
  formatCompactRelativeTime,
  formatProviderLabel
} from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitSearchIcons,
  orbitTextMeta,
  orbitTextSheetTitle,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitIcon, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';
import {
  OrbitAgentListItem,
  mapAgentCardToListStatus,
  resolveAgentEffortDisplay,
  resolveCompactAgentModelLabel
} from '../common/OrbitAgentListItem';

@ComponentV2
export struct ArchivedSessionsSheet {
  @Local private searchQuery: string = '';
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  @Computed
  get archivedList(): AgentCardDto[] {
    return this.store.archivedAgents();
  }

  @Computed
  get filteredArchivedList(): AgentCardDto[] {
    const list = this.archivedList;
    const q = this.searchQuery.trim().toLowerCase();
    if (q.length === 0) {
      return list;
    }
    const out: AgentCardDto[] = [];
    for (let i = 0; i < list.length; i++) {
      const ag = list[i];
      if (
        ag.title.toLowerCase().includes(q) ||
        ag.cwd.toLowerCase().includes(q) ||
        formatProviderLabel(ag.provider).toLowerCase().includes(q)
      ) {
        out.push(ag);
      }
    }
    return out;
  }

  private confirmPermanentDelete(agent: AgentCardDto): void {
    const originHostId = this.store.selectedHostId;
    const label = agent.title.trim().length > 0 ? agent.title.trim() : formatProviderLabel(agent.provider);
    this.getUIContext().showAlertDialog({
      title: $r('app.string.archived_delete_title', label),
      message: $r('app.string.archived_delete_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: this.store.palette.fgSecondary,
        action: () => {
          // Dismissed
        }
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: this.store.palette.statusDanger,
        action: () => {
          if (this.store.selectedHostId === originHostId) {
            this.store.deleteSessionPermanently(agent.agent_id);
          }
        }
      }
    });
  }

  build() {
    Column({ space: OrbitTokens.SPACE_MD }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          Text($r('app.string.archived_title'))
            .attributeModifier(orbitTextSheetTitle(this.store.palette.fgPrimary, FontWeight.Bold))
          Text($r('app.string.archived_subtitle_count', this.archivedList.length))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_x'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.action_close'))
        .onClick(() => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.store.showArchivedSessionsSheet = false;
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.archivedList.length > 0) {
        Search({ value: this.searchQuery, placeholder: $r('app.string.archived_search_placeholder') })
          .attributeModifier(orbitSearchIcons(this.store.palette))
          .width('100%')
          .height(OrbitTokens.HIT_COMPACT)
          .backgroundColor(this.store.palette.listCard)
          .placeholderColor(this.store.palette.fgMuted)
          .fontColor(this.store.palette.fgPrimary)
          .textFont({ size: OrbitTokens.FONT_SUBHEAD })
          .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD })
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .onChange((val: string) => {
            this.searchQuery = val;
          })
      }

      if (this.archivedList.length === 0) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.archived_empty_title'))
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
          Text($r('app.string.archived_empty_hint'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .textAlign(TextAlign.Center)
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_XL)
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .alignItems(HorizontalAlign.Center)
      } else if (this.filteredArchivedList.length === 0) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.search_no_results'))
            .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_XL)
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          ForEach(
            this.filteredArchivedList,
            (ag: AgentCardDto) => {
              ListItem() {
                Column({ space: 0 }) {
                  OrbitAgentListItem({
                    variant: 'row',
                    title: ag.title.trim().length > 0 ? ag.title : formatProviderLabel(ag.provider),
                    status: mapAgentCardToListStatus(ag),
                    avatarSeedKey: ag.agent_id,
                    provider: ag.provider,
                    modelLabel: resolveCompactAgentModelLabel(
                      ag,
                      this.store.currentHostDetail?.provider_catalogs ?? []
                    ),
                    effortLabel: resolveAgentEffortDisplay(ag),
                    agentLabel: formatProviderLabel(ag.provider),
                    secondaryMeta: basenameOfPath(ag.cwd),
                    titleTrailingText: formatCompactRelativeTime(ag.updated_at_rfc3339),
                    interactive: false
                  })

                  Divider()
                    .strokeWidth(OrbitTokens.HAIRLINE)
                    .color(this.store.palette.hairline)

                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Blank()
                    Button($r('app.string.archived_restore_action'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.subtleSurface)
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 14, right: 14 })
                      .onClick(() => {
                        this.store.unarchiveSession(ag.agent_id);
                      })

                    Button({ type: ButtonType.Circle, stateEffect: true }) {
                      OrbitIcon({
                        icon: $r('app.media.ic_lucide_trash_2'),
                        iconSize: 15,
                        iconColor: this.store.palette.statusDanger
                      })
                    }
                    .width(OrbitTokens.HIT_COMPACT)
                    .height(OrbitTokens.HIT_COMPACT)
                    .padding(0)
                    .backgroundColor(Color.Transparent)
                    .accessibilityText($r('app.string.archived_delete_a11y'))
                    .onClick(() => {
                      this.confirmPermanentDelete(ag);
                    })
                  }
                  .width('100%')
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_SM,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .alignItems(VerticalAlign.Center)
                }
                .width('100%')
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                .clip(true)
              }
            },
            (ag: AgentCardDto): string => `arch_${ag.agent_id}_${ag.updated_at_rfc3339}`
          )
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: OrbitTokens.SPACE_LG,
      bottom: Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
    })
    .backgroundColor(this.store.palette.groupedCanvas)
  }
}
