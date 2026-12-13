import { LengthMetrics } from '@kit.ArkUI';
import {
  HostCardDto,
  ProviderModelCatalogDto,
  formatProviderLabel
} from '../../model/OrbitTypes';
import {
  ArchivedSessionDeleteTarget,
  ArchivedSessionEntryDto,
  OrbitHarmonyStore
} from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  ORBIT_COLOR,
  OrbitSearchIconModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitSearchIcons,
  orbitTextMeta,
  orbitTextSubhead,
  orbitTextTitle
} from '../../theme/OrbitTokens';
import {
  OrbitHeaderIconButton,
  OrbitSectionHeader,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { OrbitAgentListItem } from '../common/OrbitAgentListItem';
import { formatCompactSidebarHostLabel } from '../shell/TopBarDisplayModel';
import {
  OrbitPullRefreshController,
  resolveSettingsDetailSafeLeftVp,
  settleSettingsPullRefreshWork
} from '../settings/OrbitSettingsNavModel';
import {
  OrbitArchivedFlatRow,
  OrbitArchivedProjection,
  OrbitArchivedSessionRowVm,
  projectArchivedSessions,
  resolveArchivedBucketTitle,
  resolveArchivedCardBorder,
  resolveArchivedCardRadius
} from './OrbitArchivedSessionsModel';

const STRIP_FADING_EDGE_VP: number = 20;

interface ArchivedHostChipVm {
  hostId: string;
  label: string;
}

/**
 * Shared full-screen Archived Sessions body used by both:
 * - `OrbitSettingsArchivedSessionsPage` (`NavDestination` inside Settings `Navigation` Stack/Split)
 * - `OrbitArchivedSessionsPage` (standalone full-screen `bindContentCover` from Sidebar filter menu)
 *
 * Interactions:
 * - Tap row body -> restore and immediately open the conversation.
 * - Tap right "Restore" capsule -> restore in-place so multiple threads can be restored cleanly.
 * - Swipe left (`swipeAction`) -> circular Restore + Permanent Delete (with confirmation dialog).
 * - Empty Archive / Delete filtered -> destructive batch delete with confirmation dialog.
 */
@ComponentV2
struct OrbitArchivedSessionsBody {
  @Param embeddedInSettingsNav: boolean = false;
  @Event onClose: () => void = (): void => {};

  @Local private searchQuery: string = '';
  @Local private selectedHostFilter: string = '';
  @Local private selectedProjectFilter: string = '';
  @Local private isRefreshing: boolean = false;

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private readonly fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  private readonly searchIconsMod: OrbitSearchIconModifier = orbitSearchIcons(ORBIT_COLOR);
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  private pageMounted: boolean = false;

  aboutToAppear(): void {
    this.pageMounted = true;
    void this.store.refreshAllHostsForArchivedAsync();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pullRefreshCtrl.onScopeChanged('disappear');
    this.isRefreshing = false;
    this.store.shellStore.setTextInputFocused(false);
  }

  @Computed
  get archivedEntries(): ArchivedSessionEntryDto[] {
    return this.store.allArchivedSessions();
  }

  @Computed
  get hostChipVms(): ArchivedHostChipVm[] {
    const hosts: HostCardDto[] = this.fleetStore.hosts;
    const names: string[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      names.push(hosts[i].display_name);
    }
    const out: ArchivedHostChipVm[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      const h = hosts[i];
      const compact = formatCompactSidebarHostLabel(h.display_name, names);
      out.push({
        hostId: h.host_id,
        label: compact.length > 0 ? compact : h.display_name
      });
    }
    return out;
  }

  @Computed
  get projection(): OrbitArchivedProjection {
    const _rev = this.fleetStore.hostDetailRevision;
    const hosts = this.fleetStore.hosts;
    if (_rev < 0 && hosts.length < 0) {
      return {
        totalCount: 0,
        filteredCount: 0,
        projectOptions: [],
        filteredItems: [],
        flatRows: []
      };
    }
    const compactMap: Map<string, string> = new Map<string, string>();
    const catalogsMap: Map<string, ProviderModelCatalogDto[]> = new Map<string, ProviderModelCatalogDto[]>();
    const chips = this.hostChipVms;
    for (let i = 0; i < chips.length; i += 1) {
      compactMap.set(chips[i].hostId, chips[i].label);
      const detail = this.fleetStore.getCachedHostDetail(chips[i].hostId);
      if (detail !== null && detail.provider_catalogs.length > 0) {
        catalogsMap.set(chips[i].hostId, detail.provider_catalogs);
      }
    }
    const activeHostFilter = this.selectedHostFilter.length > 0 && compactMap.has(this.selectedHostFilter)
      ? this.selectedHostFilter
      : '';
    return projectArchivedSessions(
      this.archivedEntries,
      this.searchQuery,
      activeHostFilter,
      this.selectedProjectFilter,
      hosts.length > 1,
      compactMap,
      catalogsMap
    );
  }

  @Computed
  get hasActiveFilter(): boolean {
    return (
      this.searchQuery.trim().length > 0 ||
      this.selectedHostFilter.length > 0 ||
      this.selectedProjectFilter.length > 0
    );
  }

  private clearAllFilters(): void {
    this.searchQuery = '';
    this.selectedHostFilter = '';
    this.selectedProjectFilter = '';
    this.store.triggerHapticPreset('selection');
  }

  private handlePullRefresh(): void {
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      `archived::${this.selectedHostFilter}`,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.store.refreshAllHostsForArchivedAsync();
        });
      },
      (refreshing: boolean): void => {
        if (this.pageMounted) {
          this.isRefreshing = refreshing;
        }
      }
    );
  }

  private confirmPermanentDelete(entry: ArchivedSessionEntryDto): void {
    const agent = entry.agent;
    const targetHostId = entry.hostId;
    const label = agent.title.trim().length > 0
      ? agent.title.trim()
      : formatProviderLabel(agent.provider);
    this.getUIContext().showAlertDialog({
      title: $r('app.string.archived_delete_title', label),
      message: $r('app.string.archived_delete_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.store.deleteSessionPermanently(agent.agent_id, targetHostId);
        }
      }
    });
  }

  private confirmEmptyFilteredOrAll(): void {
    const items = this.projection.filteredItems;
    if (items.length === 0) {
      return;
    }
    const targets: ArchivedSessionDeleteTarget[] = [];
    for (let i = 0; i < items.length; i += 1) {
      targets.push({
        hostId: items[i].hostId,
        agentId: items[i].agentId
      });
    }
    const isSubset = targets.length < this.projection.totalCount;
    this.getUIContext().showAlertDialog({
      title: isSubset
        ? $r('app.string.archived_empty_filtered_confirm_title', targets.length)
        : $r('app.string.archived_empty_confirm_title'),
      message: $r('app.string.archived_empty_confirm_message', targets.length),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.store.deleteArchivedSessionsBatch(targets);
        }
      }
    });
  }

  @Builder
  private renderStandaloneHeader() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_MD }) {
        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.chevron_backward'),
          iconColor: ORBIT_COLOR.iconPrimary,
          accessibilityLabel: $r('app.string.action_close'),
          onAction: (): void => {
            this.store.shellStore.setTextInputFocused(false);
            dismissHarmonyKeyboard(this.getUIContext());
            this.onClose();
          }
        })

        Text($r('app.string.archived_title'))
          .attributeModifier(orbitTextTitle(ORBIT_COLOR.fgPrimary))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .constraintSize({
        minHeight: OrbitTokens.TOP_BAR_HEIGHT,
        maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH
      })
      .padding({
        left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
        right: OrbitTokens.SPACE_LG + this.store.safeRightVp
      })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
  }

  @Builder
  private renderHostFilterStrip() {
    if (this.hostChipVms.length > 1 && this.projection.totalCount > 0) {
      Scroll() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Button($r('app.string.archived_filter_all_hosts'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(
                this.selectedHostFilter.length === 0 ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgSecondary,
                this.selectedHostFilter.length === 0 ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.listCard
              )
            )
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD, maxWidth: 200 })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
            .border({
              width: OrbitTokens.HAIRLINE,
              color: this.selectedHostFilter.length === 0 ? Color.Transparent : ORBIT_COLOR.hairline
            })
            .accessibilitySelected(this.selectedHostFilter.length === 0)
            .onClick((): void => {
              this.selectedHostFilter = '';
              this.selectedProjectFilter = '';
              this.store.triggerHapticPreset('selection');
            })

          ForEach(
            this.hostChipVms,
            (chip: ArchivedHostChipVm): void => {
              Button(chip.label, { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(
                    this.selectedHostFilter === chip.hostId ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgSecondary,
                    this.selectedHostFilter === chip.hostId ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.listCard
                  )
                )
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD, maxWidth: 200 })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                .border({
                  width: OrbitTokens.HAIRLINE,
                  color: this.selectedHostFilter === chip.hostId ? Color.Transparent : ORBIT_COLOR.hairline
                })
                .accessibilitySelected(this.selectedHostFilter === chip.hostId)
                .onClick((): void => {
                  this.selectedHostFilter = chip.hostId;
                  this.selectedProjectFilter = '';
                  this.store.triggerHapticPreset('selection');
                })
            },
            (chip: ArchivedHostChipVm): string => `arch_host_${chip.hostId}_${chip.label}`
          )
        }
        .padding({ top: 2, bottom: 2 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(STRIP_FADING_EDGE_VP) })
      .width('100%')
    }
  }

  @Builder
  private renderProjectFilterStrip() {
    if (this.projection.projectOptions.length > 1) {
      Scroll() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Button($r('app.string.archived_filter_all_projects'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(
                this.selectedProjectFilter.length === 0 ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgSecondary,
                this.selectedProjectFilter.length === 0 ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.listCard
              )
            )
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD, maxWidth: 200 })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 5, bottom: 5 })
            .border({
              width: OrbitTokens.HAIRLINE,
              color: this.selectedProjectFilter.length === 0 ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.hairline
            })
            .accessibilitySelected(this.selectedProjectFilter.length === 0)
            .onClick((): void => {
              this.selectedProjectFilter = '';
              this.store.triggerHapticPreset('selection');
            })

          ForEach(
            this.projection.projectOptions,
            (projName: string): void => {
              Button(projName, { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(
                    this.selectedProjectFilter === projName ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgSecondary,
                    this.selectedProjectFilter === projName ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.listCard
                  )
                )
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD, maxWidth: 200 })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 5, bottom: 5 })
                .border({
                  width: OrbitTokens.HAIRLINE,
                  color: this.selectedProjectFilter === projName ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.hairline
                })
                .accessibilitySelected(this.selectedProjectFilter === projName)
                .onClick((): void => {
                  this.selectedProjectFilter = projName;
                  this.store.triggerHapticPreset('selection');
                })
            },
            (projName: string): string => `arch_proj_${projName}`
          )
        }
        .padding({ top: 2, bottom: 2 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(STRIP_FADING_EDGE_VP) })
      .width('100%')
    }
  }

  @Builder
  private renderSwipeActions(row: OrbitArchivedSessionRowVm) {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.arrow_counterclockwise'))
          .fontSize(18)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.onAccent])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
      .accessibilityText($r('app.string.archived_restore_action'))
      .onClick((): void => {
        this.store.unarchiveSession(row.agentId, row.hostId);
      })

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.trash'))
          .fontSize(18)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.onAccent])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(ORBIT_COLOR.statusDanger)
      .accessibilityText($r('app.string.archived_delete_a11y'))
      .onClick((): void => {
        this.store.triggerHapticPreset('warning');
        this.confirmPermanentDelete(row.entry);
      })
    }
    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_XS })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderArchivedItemRow(flatRow: OrbitArchivedFlatRow) {
    if (flatRow.item !== null) {
      Column({ space: 0 }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Row() {
            OrbitAgentListItem({
              variant: 'row',
              title: flatRow.item.title,
              status: flatRow.item.status,
              avatarSeedKey: flatRow.item.agentId,
              provider: flatRow.item.provider,
              modelLabel: flatRow.item.modelLabel,
              effortLabel: flatRow.item.effortLabel,
              agentLabel: flatRow.item.agentLabel,
              secondaryMeta: flatRow.item.secondaryMeta,
              titleTrailingText: flatRow.item.titleTrailingText,
              surfaceColor: Color.Transparent,
              interactive: true,
              triggerHaptic: true,
              onItemClick: (): void => {
                const target = flatRow.item;
                if (target !== null) {
                  dismissHarmonyKeyboard(this.getUIContext());
                  this.store.restoreAndOpenArchivedSession(target.agentId, target.hostId);
                }
              }
            })
          }
          .layoutWeight(1)
          .accessibilityDescription($r('app.string.archived_open_hint_a11y'))

          Button($r('app.string.archived_restore_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
            )
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: 5,
              bottom: 5
            })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .flexShrink(0)
            .accessibilityText($r('app.string.archived_restore_action'))
            .onClick((): void => {
              const target = flatRow.item;
              if (target !== null) {
                this.store.unarchiveSession(target.agentId, target.hostId);
              }
            })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_XS,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .alignItems(VerticalAlign.Center)

        if (!flatRow.isLastInGroup) {
          Divider()
            .strokeWidth(OrbitTokens.HAIRLINE)
            .color(ORBIT_COLOR.hairline)
            .margin({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_MD })
        }
      }
      .width('100%')
      .backgroundColor(ORBIT_COLOR.listCard)
      .borderRadius(resolveArchivedCardRadius(flatRow.isFirstInGroup, flatRow.isLastInGroup))
      .border(resolveArchivedCardBorder(flatRow.isFirstInGroup, flatRow.isLastInGroup))
      .clip(true)
    }
  }

  build() {
    Column({ space: 0 }) {
      if (!this.embeddedInSettingsNav) {
        this.renderStandaloneHeader()
      }

      Column({ space: 0 }) {
        if (this.projection.totalCount > 0) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Search({
              value: this.searchQuery,
              placeholder: $r('app.string.archived_search_placeholder')
            })
              .attributeModifier(this.searchIconsMod)
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .backgroundColor(ORBIT_COLOR.listCard)
              .placeholderColor(ORBIT_COLOR.fgMuted)
              .fontColor(ORBIT_COLOR.fgPrimary)
              .textFont({ size: OrbitTokens.FONT_SUBHEAD })
              .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD })
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .margin(0)
              .onFocus((): void => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur((): void => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((val: string): void => {
                this.searchQuery = val;
              })
              .onSubmit((): void => {
                dismissHarmonyKeyboard(this.getUIContext());
              })

            this.renderHostFilterStrip()
            this.renderProjectFilterStrip()

            Row({ space: OrbitTokens.SPACE_SM }) {
              Text(
                this.fleetStore.hosts.length > 1 && this.selectedHostFilter.length === 0 && !this.hasActiveFilter
                  ? $r('app.string.archived_subtitle_fleet_count', this.projection.filteredCount)
                  : $r('app.string.archived_subtitle_count', this.projection.filteredCount)
              )
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                .fontFeature('"tnum" 1')
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .layoutWeight(1)

              if (this.projection.filteredCount > 0) {
                Button(
                  this.hasActiveFilter
                    ? $r('app.string.archived_empty_filtered_action', this.projection.filteredCount)
                    : $r('app.string.archived_empty_archive_action'),
                  { type: ButtonType.Normal, stateEffect: true }
                )
                  .attributeModifier(orbitButtonMeta(ORBIT_COLOR.statusDanger, Color.Transparent))
                  .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                  .padding({
                    left: OrbitTokens.SPACE_SM,
                    right: OrbitTokens.SPACE_SM,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick((): void => {
                    dismissHarmonyKeyboard(this.getUIContext());
                    this.confirmEmptyFilteredOrAll();
                  })
              }
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_LG + (
              this.embeddedInSettingsNav
                ? resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp)
                : this.store.safeLeftVp
            ),
            right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
        }

        Refresh({ refreshing: $$this.isRefreshing }) {
          if (this.projection.totalCount === 0) {
            Scroll() {
              Column({ space: OrbitTokens.SPACE_SM }) {
                SymbolGlyph($r('sys.symbol.archivebox'))
                  .fontSize(32)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.fgMuted])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text($r('app.string.archived_empty_title'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .textAlign(TextAlign.Center)
                Text($r('app.string.archived_empty_hint'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .textAlign(TextAlign.Center)
              }
              .width('100%')
              .constraintSize({ minHeight: '100%' })
              .padding({ left: OrbitTokens.SPACE_XL, right: OrbitTokens.SPACE_XL })
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
            }
            .width('100%')
            .height('100%')
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          } else if (this.projection.filteredCount === 0) {
            Scroll() {
              Column({ space: OrbitTokens.SPACE_MD }) {
                SymbolGlyph($r('sys.symbol.magnifyingglass'))
                  .fontSize(30)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.fgMuted])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text($r('app.string.search_no_results'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .textAlign(TextAlign.Center)
                if (this.hasActiveFilter) {
                  Button($r('app.string.archived_clear_filters'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: 6,
                      bottom: 6
                    })
                    .onClick((): void => {
                      this.clearAllFilters();
                    })
                }
              }
              .width('100%')
              .constraintSize({ minHeight: '100%' })
              .padding({ left: OrbitTokens.SPACE_XL, right: OrbitTokens.SPACE_XL })
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
            }
            .width('100%')
            .height('100%')
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          } else {
            List({ space: 0 }) {
              Repeat<OrbitArchivedFlatRow>(this.projection.flatRows)
                .key((row: OrbitArchivedFlatRow): string => row.key)
                .templateId((row: OrbitArchivedFlatRow): string => row.kind)
                .template('header', (ri: RepeatItem<OrbitArchivedFlatRow>): void => {
                  ListItem() {
                    OrbitSectionHeader({
                      title: resolveArchivedBucketTitle(ri.item.bucket),
                      isFirst: ri.item.isFirstSection
                    })
                  }
                })
                .template('item', (ri: RepeatItem<OrbitArchivedFlatRow>): void => {
                  ListItem() {
                    this.renderArchivedItemRow(ri.item)
                  }
                  .swipeAction(
                    ri.item.item !== null
                      ? {
                          end: {
                            builder: (): void => {
                              if (ri.item.item !== null) {
                                this.renderSwipeActions(ri.item.item);
                              }
                            }
                          }
                        }
                      : undefined
                  )
                })
                .virtualScroll({ totalCount: this.projection.flatRows.length })
            }
            .width('100%')
            .height('100%')
            .cachedCount(6)
            .padding({
              left: OrbitTokens.SPACE_LG + (this.embeddedInSettingsNav ? 0 : this.store.safeLeftVp),
              right: OrbitTokens.SPACE_LG + (this.embeddedInSettingsNav ? 0 : this.store.safeRightVp),
              top: 0,
              bottom: this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_MD
                : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
            })
            .scrollBar(BarState.Auto)
            .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
            .onWillScroll(
              (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
                if (
                  (this.store.keyboardHeightVp > 0 || this.store.shellStore.isTextInputFocused) &&
                  isUserInitiatedScrollSource(scrollSource) &&
                  Math.abs(scrollOffset) > 1
                ) {
                  dismissHarmonyKeyboard(this.getUIContext());
                }
              }
            )
          }
        }
        .pullToRefresh(true)
        .onRefreshing((): void => {
          this.handlePullRefresh();
        })
        .width('100%')
        .layoutWeight(1)
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Center)
  }
}

/**
 * Settings-embedded `NavDestination` wrapper so Archived Sessions integrates natively into
 * `OrbitSettingsRoot`'s `Navigation` Stack (phones) and `NavigationMode.Split` (foldables/tablets).
 */
@ComponentV2
export struct OrbitSettingsArchivedSessionsPage {
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  build() {
    NavDestination() {
      OrbitArchivedSessionsBody({
        embeddedInSettingsNav: true
      })
    }
    .title($r('app.string.settings_item_archived'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      void this.store.refreshAllHostsForArchivedAsync();
    })
  }
}

/**
 * Standalone full-screen `bindContentCover` page for direct opening from the Sidebar filter menu.
 */
@ComponentV2
export struct OrbitArchivedSessionsPage {
  @Event onClose: () => void = (): void => {};
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  build() {
    Column({ space: 0 }) {
      // Status-bar / cutout clearance identical to OrbitSettingsRoot & OrbitAutomationsPage
      Column()
        .width('100%')
        .height(this.store.safeTopVp)
        .backgroundColor(ORBIT_COLOR.groupedCanvas)

      Column({ space: 0 }) {
        OrbitArchivedSessionsBody({
          embeddedInSettingsNav: false,
          onClose: (): void => {
            this.onClose();
          }
        })
      }
      .width('100%')
      .layoutWeight(1)

      // Synchronized keyboard avoidance spacer matching OrbitSettingsRoot
      Column()
        .width('100%')
        .height(this.store.keyboardHeightVp)
        .backgroundColor(ORBIT_COLOR.groupedCanvas)
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
