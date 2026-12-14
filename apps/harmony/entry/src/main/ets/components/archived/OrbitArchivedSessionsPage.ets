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
  ORBIT_INLINE_PILL_HIT_REGIONS,
  OrbitSearchIconModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitCompactMenu,
  orbitInteractiveRowBg,
  orbitMenuCustomItem,
  orbitSearchIcons,
  orbitTextMeta,
  orbitTextSubhead,
  orbitTextTitle
} from '../../theme/OrbitTokens';
import {
  OrbitHeaderIconButton,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitOptionsPopover,
  OrbitSectionHeader,
  OrbitSelectOption,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import { formatCompactSidebarHostLabel } from '../shell/TopBarDisplayModel';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { resolveSettingsDetailSafeLeftVp } from '../settings/OrbitSettingsNavModel';
import {
  OrbitArchivedProjection,
  OrbitArchivedSessionRowVm,
  projectArchivedSessions,
  resolveArchivedBucketTitle
} from './OrbitArchivedSessionsModel';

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
  @Local private showHostMenu: boolean = false;
  @Local private showProjectMenu: boolean = false;

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private readonly fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  private readonly searchIconsMod: OrbitSearchIconModifier = orbitSearchIcons(ORBIT_COLOR);
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  private pageMounted: boolean = false;

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: 'archived_sessions',
        focusCooldownMs: 15_000,
        pollIntervalMs: 45_000,
        maxPollTicks: 8,
        shouldSkip: (): boolean => !this.pageMounted,
        onRevalidate: async (): Promise<void> => {
          await this.store.refreshAllHostsForArchivedAsync();
        }
      });
    }
    return this.autoRevalidate;
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.ensureAutoRevalidate().setVisible(true);
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.showHostMenu = false;
    this.showProjectMenu = false;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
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
        todayItems: [],
        weekItems: [],
        earlierItems: [],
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
          useImmersiveMaterial: false,
          showFallbackBorder: false,
          fallbackBgColor: $r('sys.color.comp_background_tertiary'),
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

  @Computed
  get selectedHostLabel(): ResourceStr {
    if (this.selectedHostFilter.length === 0) {
      return $r('app.string.archived_filter_all_hosts');
    }
    const chips = this.hostChipVms;
    for (let i = 0; i < chips.length; i += 1) {
      if (chips[i].hostId === this.selectedHostFilter) {
        return chips[i].label;
      }
    }
    return $r('app.string.archived_filter_all_hosts');
  }

  @Computed
  get selectedProjectLabel(): ResourceStr {
    if (this.selectedProjectFilter.length === 0) {
      return $r('app.string.archived_filter_all_projects');
    }
    const opts = this.projection.projectOptions;
    for (let i = 0; i < opts.length; i += 1) {
      if (opts[i] === this.selectedProjectFilter) {
        return opts[i];
      }
    }
    return $r('app.string.archived_filter_all_projects');
  }

  @Computed
  get hostFilterSelectOptions(): OrbitSelectOption[] {
    const out: OrbitSelectOption[] = [
      {
        id: '',
        label: $r('app.string.archived_filter_all_hosts'),
        selected: this.selectedHostFilter.length === 0
      }
    ];
    const chips = this.hostChipVms;
    for (let i = 0; i < chips.length; i += 1) {
      out.push({
        id: chips[i].hostId,
        label: chips[i].label,
        selected: this.selectedHostFilter === chips[i].hostId
      });
    }
    return out;
  }

  @Computed
  get projectFilterSelectOptions(): OrbitSelectOption[] {
    const out: OrbitSelectOption[] = [
      {
        id: '',
        label: $r('app.string.archived_filter_all_projects'),
        selected: this.selectedProjectFilter.length === 0
      }
    ];
    const opts = this.projection.projectOptions;
    for (let i = 0; i < opts.length; i += 1) {
      out.push({
        id: opts[i],
        label: opts[i],
        selected: this.selectedProjectFilter === opts[i]
      });
    }
    return out;
  }

  @Builder
  private renderHostFilterPopover() {
    OrbitOptionsPopover({
      options: this.hostFilterSelectOptions,
      menuWidth: OrbitTokens.MENU_WIDTH_COMPACT,
      onSelect: (hostId: string): void => {
        this.showHostMenu = false;
        this.selectedHostFilter = hostId;
        this.selectedProjectFilter = '';
        this.store.triggerHapticPreset('selection');
      }
    })
  }

  @Builder
  private renderProjectFilterPopover() {
    OrbitOptionsPopover({
      options: this.projectFilterSelectOptions,
      menuWidth: OrbitTokens.MENU_WIDTH_SIDEBAR,
      onSelect: (projName: string): void => {
        this.showProjectMenu = false;
        this.selectedProjectFilter = projName;
        this.store.triggerHapticPreset('selection');
      }
    })
  }

  @Builder
  private renderFilterOptionsBar() {
    if (
      (this.hostChipVms.length > 1 && this.projection.totalCount > 0) ||
      this.projection.projectOptions.length > 1
    ) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.hostChipVms.length > 1 && this.projection.totalCount > 0) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            SymbolGlyph($r('sys.symbol.externaldrive'))
              .fontSize(13)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.selectedHostFilter.length > 0 ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgMuted
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)

            Text(this.selectedHostLabel)
              .attributeModifier(
                orbitTextMeta(
                  this.selectedHostFilter.length > 0 ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgPrimary,
                  this.selectedHostFilter.length > 0 ? FontWeight.Medium : FontWeight.Normal
                )
              )
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            SymbolGlyph($r('sys.symbol.chevron_down'))
              .fontSize(11)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.selectedHostFilter.length > 0 ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgMuted
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
          }
          .layoutWeight(1)
          .height(OrbitTokens.CONTROL_SM)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_SM })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(
            orbitInteractiveRowBg(
              this.selectedHostFilter.length > 0 ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.listCard,
              ORBIT_COLOR.headerBtnPressed,
              true
            )
          )
          .alignItems(VerticalAlign.Center)
          .onClick((): void => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.showProjectMenu = false;
            this.showHostMenu = !this.showHostMenu;
          })
          .bindPopup(this.showHostMenu, {
            builder: this.renderHostFilterPopover(),
            placement: Placement.BottomLeft,
            enableArrow: false,
            targetSpace: OrbitTokens.SPACE_SM,
            radius: OrbitTokens.HEADER_MENU_RADIUS,
            shadow: ShadowStyle.OUTER_DEFAULT_MD,
            backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
            mask: true,
            autoCancel: true,
            focusable: true,
            onStateChange: (event): void => {
              if (!event.isVisible) {
                this.showHostMenu = false;
              }
            }
          })
        }

        if (this.projection.projectOptions.length > 1) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            SymbolGlyph($r('sys.symbol.folder'))
              .fontSize(13)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.selectedProjectFilter.length > 0 ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgMuted
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)

            Text(this.selectedProjectLabel)
              .attributeModifier(
                orbitTextMeta(
                  this.selectedProjectFilter.length > 0 ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgPrimary,
                  this.selectedProjectFilter.length > 0 ? FontWeight.Medium : FontWeight.Normal
                )
              )
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            SymbolGlyph($r('sys.symbol.chevron_down'))
              .fontSize(11)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.selectedProjectFilter.length > 0 ? ORBIT_COLOR.accentPrimary : ORBIT_COLOR.fgMuted
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
          }
          .layoutWeight(1)
          .height(OrbitTokens.CONTROL_SM)
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_SM })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(
            orbitInteractiveRowBg(
              this.selectedProjectFilter.length > 0 ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.listCard,
              ORBIT_COLOR.headerBtnPressed,
              true
            )
          )
          .alignItems(VerticalAlign.Center)
          .onClick((): void => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.showHostMenu = false;
            this.showProjectMenu = !this.showProjectMenu;
          })
          .bindPopup(this.showProjectMenu, {
            builder: this.renderProjectFilterPopover(),
            placement: Placement.BottomRight,
            enableArrow: false,
            targetSpace: OrbitTokens.SPACE_SM,
            radius: OrbitTokens.HEADER_MENU_RADIUS,
            shadow: ShadowStyle.OUTER_DEFAULT_MD,
            backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
            mask: true,
            autoCancel: true,
            focusable: true,
            onStateChange: (event): void => {
              if (!event.isVisible) {
                this.showProjectMenu = false;
              }
            }
          })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
  }

  private resolveRowPrimaryMeta(item: OrbitArchivedSessionRowVm): string {
    const secondary = item.secondaryMeta.trim();
    if (secondary.length > 0) {
      return secondary;
    }
    const model = item.modelLabel.trim();
    if (model.length > 0 && model.toLowerCase() !== 'default') {
      return model;
    }
    return item.agentLabel.trim();
  }

  private resolveLocalizedRelativeTime(archivedAtMs: number): ResourceStr {
    if (!Number.isFinite(archivedAtMs) || archivedAtMs <= 0) {
      return '';
    }
    const deltaSecs = Math.max(0, Math.floor((Date.now() - archivedAtMs) / 1000));
    if (deltaSecs < 60) {
      return $r('app.string.time_justNow');
    }
    if (deltaSecs < 3600) {
      return $r('app.string.stage_time_mins_ago', Math.floor(deltaSecs / 60));
    }
    if (deltaSecs < 86400) {
      return $r('app.string.stage_time_hours_ago', Math.floor(deltaSecs / 3600));
    }
    if (deltaSecs < 604800) {
      return $r('app.string.stage_time_days_ago', Math.floor(deltaSecs / 86400));
    }
    return $r('app.string.archived_time_weeks_ago', Math.floor(deltaSecs / 604800));
  }

  @Builder
  private renderArchivedMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      symbol: params.symbol,
      symbolWeight: params.symbolWeight,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? OrbitTokens.MENU_SYMBOL_SIZE
    })
  }

  @Builder
  private renderArchivedRowContextMenu(item: OrbitArchivedSessionRowVm): void {
    Menu() {
      MenuItemGroup() {
        MenuItem((): void => {
          this.renderArchivedMenuAction({
            symbol: $r('sys.symbol.arrow_counterclockwise'),
            iconColor: ORBIT_COLOR.accentPrimary,
            label: $r('app.string.archived_restore_action')
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick((): void => {
            this.store.unarchiveSession(item.agentId, item.hostId);
          })

        MenuItem((): void => {
          this.renderArchivedMenuAction({
            symbol: $r('sys.symbol.trash'),
            iconColor: ORBIT_COLOR.statusDanger,
            label: $r('app.string.action_delete'),
            labelColor: ORBIT_COLOR.statusDanger
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick((): void => {
            this.store.triggerHapticPreset('warning');
            this.confirmPermanentDelete(item.entry);
          })
      }
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  @Builder
  private renderArchivedSwipeDelete(item: OrbitArchivedSessionRowVm): void {
    Row() {
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.trash'))
          .fontSize(18)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([$r('sys.color.font_on_primary')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .accessibilityLevel('no')
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .backgroundColor(ORBIT_COLOR.statusDanger)
      .accessibilityText($r('app.string.archived_delete_a11y'))
      .onClick((): void => {
        this.store.triggerHapticPreset('warning');
        this.confirmPermanentDelete(item.entry);
      })
    }
    .height('100%')
    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderArchivedItemRow(item: OrbitArchivedSessionRowVm) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Text(item.title)
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        Row({ space: OrbitTokens.SPACE_XS }) {
          if (item.provider.trim().length > 0) {
            OrbitProviderBrandIcon({
              provider: item.provider,
              iconSize: 12
            })
              .flexShrink(0)
              .accessibilityLevel('no')
          }

          if (this.resolveRowPrimaryMeta(item).length > 0) {
            Text(this.resolveRowPrimaryMeta(item))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .ellipsisMode(EllipsisMode.CENTER)
              .flexShrink(1)
          }

          if (item.archivedAtMs > 0) {
            if (this.resolveRowPrimaryMeta(item).length > 0) {
              Text('·') // i18n-ignore
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .flexShrink(0)
                .accessibilityLevel('no')
            }

            Text(this.resolveLocalizedRelativeTime(item.archivedAtMs))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .flexShrink(0)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .accessibilityGroup(true)

      Button($r('app.string.archived_restore_action'), {
        type: ButtonType.Capsule,
        controlSize: ControlSize.SMALL,
        stateEffect: true
      })
        .attributeModifier(
          orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
        )
        .fontSize(OrbitTokens.FONT_META)
        .height(OrbitTokens.CONTROL_PILL_SM)
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: 0,
          bottom: 0
        })
        .labelStyle({
          maxLines: 1,
          overflow: TextOverflow.Ellipsis,
          font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
        })
        .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
        .flexShrink(0)
        .accessibilityText($r('app.string.archived_restore_action'))
        .onClick((): void => {
          this.store.unarchiveSession(item.agentId, item.hostId);
        })
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.SPACE_MD,
      bottom: OrbitTokens.SPACE_MD
    })
    .alignItems(VerticalAlign.Center)
    .backgroundColor(ORBIT_COLOR.listCard)
    .bindContextMenu(this.renderArchivedRowContextMenu(item), ResponseType.LongPress)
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

            this.renderFilterOptionsBar()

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
                  { type: ButtonType.Normal, controlSize: ControlSize.SMALL, stateEffect: true }
                )
                  .attributeModifier(orbitButtonMeta(ORBIT_COLOR.statusDanger, Color.Transparent))
                  .fontSize(OrbitTokens.FONT_META)
                  .height(OrbitTokens.CONTROL_PILL_SM)
                  .labelStyle({
                    maxLines: 1,
                    overflow: TextOverflow.Ellipsis,
                    font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                  })
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .padding({
                    left: OrbitTokens.SPACE_SM,
                    right: OrbitTokens.SPACE_SM,
                    top: 0,
                    bottom: 0
                  })
                  .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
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

        Column({ space: 0 }) {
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
                  Button($r('app.string.archived_clear_filters'), {
                    type: ButtonType.Capsule,
                    controlSize: ControlSize.SMALL,
                    stateEffect: true
                  })
                    .attributeModifier(orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface))
                    .fontSize(OrbitTokens.FONT_META)
                    .height(OrbitTokens.CONTROL_PILL_MD)
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: 0,
                      bottom: 0
                    })
                    .labelStyle({
                      maxLines: 1,
                      overflow: TextOverflow.Ellipsis,
                      font: { size: OrbitTokens.FONT_META, weight: FontWeight.Medium }
                    })
                    .responseRegion(ORBIT_INLINE_PILL_HIT_REGIONS)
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
              if (this.projection.todayItems.length > 0) {
                ListItem() {
                  OrbitSectionHeader({
                    title: resolveArchivedBucketTitle('today'),
                    isFirst: true
                  })
                }
                ListItemGroup() {
                  Repeat<OrbitArchivedSessionRowVm>(this.projection.todayItems)
                    .each((ri: RepeatItem<OrbitArchivedSessionRowVm>): void => {
                      ListItem() {
                        this.renderArchivedItemRow(ri.item)
                      }
                      .swipeAction({
                        end: {
                          builder: (): void => {
                            this.renderArchivedSwipeDelete(ri.item);
                          }
                        }
                      })
                    })
                    .key((item: OrbitArchivedSessionRowVm): string => item.key)
                    .virtualScroll({ totalCount: this.projection.todayItems.length })
                }
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .clip(true)
                .divider({
                  strokeWidth: OrbitTokens.HAIRLINE,
                  color: ORBIT_COLOR.hairline,
                  startMargin: OrbitTokens.SPACE_LG,
                  endMargin: OrbitTokens.SPACE_LG
                })
              }

              if (this.projection.weekItems.length > 0) {
                ListItem() {
                  OrbitSectionHeader({
                    title: resolveArchivedBucketTitle('this_week'),
                    isFirst: this.projection.todayItems.length === 0
                  })
                }
                ListItemGroup() {
                  Repeat<OrbitArchivedSessionRowVm>(this.projection.weekItems)
                    .each((ri: RepeatItem<OrbitArchivedSessionRowVm>): void => {
                      ListItem() {
                        this.renderArchivedItemRow(ri.item)
                      }
                      .swipeAction({
                        end: {
                          builder: (): void => {
                            this.renderArchivedSwipeDelete(ri.item);
                          }
                        }
                      })
                    })
                    .key((item: OrbitArchivedSessionRowVm): string => item.key)
                    .virtualScroll({ totalCount: this.projection.weekItems.length })
                }
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .clip(true)
                .divider({
                  strokeWidth: OrbitTokens.HAIRLINE,
                  color: ORBIT_COLOR.hairline,
                  startMargin: OrbitTokens.SPACE_LG,
                  endMargin: OrbitTokens.SPACE_LG
                })
              }

              if (this.projection.earlierItems.length > 0) {
                ListItem() {
                  OrbitSectionHeader({
                    title: resolveArchivedBucketTitle('earlier'),
                    isFirst: this.projection.todayItems.length === 0 && this.projection.weekItems.length === 0
                  })
                }
                ListItemGroup() {
                  Repeat<OrbitArchivedSessionRowVm>(this.projection.earlierItems)
                    .each((ri: RepeatItem<OrbitArchivedSessionRowVm>): void => {
                      ListItem() {
                        this.renderArchivedItemRow(ri.item)
                      }
                      .swipeAction({
                        end: {
                          builder: (): void => {
                            this.renderArchivedSwipeDelete(ri.item);
                          }
                        }
                      })
                    })
                    .key((item: OrbitArchivedSessionRowVm): string => item.key)
                    .virtualScroll({ totalCount: this.projection.earlierItems.length })
                }
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .clip(true)
                .divider({
                  strokeWidth: OrbitTokens.HAIRLINE,
                  color: ORBIT_COLOR.hairline,
                  startMargin: OrbitTokens.SPACE_LG,
                  endMargin: OrbitTokens.SPACE_LG
                })
              }
            }
            .width('100%')
            .height('100%')
            .cachedCount(6)
            .padding({
              left: OrbitTokens.SPACE_LG + (
                this.embeddedInSettingsNav
                  ? resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp)
                  : this.store.safeLeftVp
              ),
              right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
              top: 0,
              bottom: 0
            })
            .contentEndOffset(
              this.store.keyboardHeightVp > 0
                ? OrbitTokens.SPACE_MD
                : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
            )
            .scrollBar(BarState.Auto)
            .edgeEffect(this.embeddedInSettingsNav ? EdgeEffect.None : EdgeEffect.Spring)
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
