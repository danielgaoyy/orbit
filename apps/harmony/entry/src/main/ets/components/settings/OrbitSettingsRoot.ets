import { resolveEffectiveOrbitLanguage } from '../../model/OrbitDeviceBridge';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitInteractiveRowBg,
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
import { formatCompactSidebarHostLabel } from '../shell/TopBarDisplayModel';
import {
  OrbitSettingsDestinationId,
  OrbitSettingsNavParam,
  OrbitSettingsSearchHit,
  localizeSettingsSearchGroupForEffective,
  localizeSettingsSearchTitleForEffective,
  resolveOrbitSettingsInitialDestination,
  searchOrbitSettings
} from './OrbitSettingsNavModel';
import {
  OrbitSettingsAppearancePage,
  OrbitSettingsGeneralPage,
  OrbitSettingsNotificationsPage
} from './OrbitSettingsPreferencesPages';
import {
  OrbitSettingsCloudSyncPage,
  OrbitSettingsHostDetailPage,
  OrbitSettingsHostsPage,
  OrbitSettingsPairHostPage
} from './OrbitSettingsFleetPages';
import {
  OrbitSettingsAgentsModelsPage,
  OrbitSettingsPermissionsGuardianPage,
  OrbitSettingsUsageQuotasPage
} from './OrbitSettingsAgentsSafetyPages';
import {
  OrbitSettingsMcpPage,
  OrbitSettingsMemoryPage,
  OrbitSettingsPluginsPage,
  OrbitSettingsSandboxPage,
  OrbitSettingsSkillsPage
} from './OrbitSettingsExtensionsPages';
import { OrbitSettingsArchivedSessionsPage } from '../archived/OrbitArchivedSessionsPage';

const NAV_ICON_SLOT_VP: number = 24;
const NAV_ROW_DIVIDER_START_VP: number =
  OrbitTokens.SPACE_LG + NAV_ICON_SLOT_VP + OrbitTokens.SPACE_MD;

interface SettingsHostChipEntry {
  hostId: string;
  displayName: string;
  compactLabel: string;
}

interface LocalizedSettingsSearchHit {
  id: string;
  destination: OrbitSettingsDestinationId;
  focusKey: string;
  title: string;
  group: string;
}

@ComponentV2
export struct OrbitSettingsRoot {
  @Param initialDestination: string = '';
  @Param initialHostId: string = '';
  @Event onClose: () => void = () => {};

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private shellStore: OrbitShellStore = orbitRuntime().shellStore;
  private readonly navPathStack: NavPathStack = new NavPathStack();
  @Local private searchQuery: string = '';
  @Local private targetHostId: string = '';
  @Local private inspectedHostId: string = '';
  @Local private rootScopeEpoch: number = 0;
  @Local private activeDestinationName: string = '';
  private pageMounted: boolean = false;
  private initialDestinationApplied: boolean = false;
  private readonly subpageBackHandler: () => boolean = (): boolean => {
    const minStackSize = this.isSplitMode ? 1 : 0;
    if (this.navPathStack.size() > minStackSize) {
      dismissHarmonyKeyboard(this.getUIContext());
      this.navPathStack.pop();
      this.syncActiveDestinationFromStack();
      return true;
    }
    return false;
  };

  @Computed
  get isSplitMode(): boolean {
    return this.shellStore.breakpoint !== 'sm';
  }

  private syncActiveDestinationFromStack(): void {
    const names = this.navPathStack.getAllPathName();
    this.activeDestinationName = names.length > 0 ? names[names.length - 1] : '';
  }

  private isMasterDestinationSelected(dest: OrbitSettingsDestinationId): boolean {
    if (!this.isSplitMode) {
      return false;
    }
    if (this.activeDestinationName === dest) {
      return true;
    }
    return dest === 'hosts' &&
      (this.activeDestinationName === 'host_detail' || this.activeDestinationName === 'pair_host');
  }

  @Monitor('shellStore.breakpoint')
  onBreakpointChanged(_mon: IMonitor): void {
    if (!this.pageMounted) {
      return;
    }
    if (this.isSplitMode && this.navPathStack.size() === 0) {
      const param: OrbitSettingsNavParam = {
        hostId: this.resolvedHostId,
        focusKey: 'general'
      };
      this.navPathStack.pushPath({ name: 'general', param: param }, false);
      this.activeDestinationName = 'general';
    } else {
      this.syncActiveDestinationFromStack();
    }
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.store.shellStore.setFullScreenSubpageBackHandler(this.subpageBackHandler);
    this.targetHostId = this.initialHostId.trim().length > 0
      ? this.initialHostId.trim()
      : this.store.selectedHostId.trim();
    if (this.targetHostId.length === 0 && this.store.hosts.length > 0) {
      this.targetHostId = this.store.hosts[0].host_id;
    }
    this.store.refreshCloudSyncStatus();
    this.store.probeNotificationPermission();
  }

  private applyInitialDestinationOnce(): void {
    if (this.initialDestinationApplied || !this.pageMounted) {
      return;
    }
    this.initialDestinationApplied = true;
    const initial = resolveOrbitSettingsInitialDestination(this.initialDestination);
    if (initial !== '') {
      const param: OrbitSettingsNavParam = {
        hostId: this.resolvedHostId,
        focusKey: initial
      };
      this.navPathStack.pushPath({ name: initial, param: param }, false);
      this.activeDestinationName = initial;
    } else if (this.isSplitMode) {
      const param: OrbitSettingsNavParam = {
        hostId: this.resolvedHostId,
        focusKey: 'general'
      };
      this.navPathStack.pushPath({ name: 'general', param: param }, false);
      this.activeDestinationName = 'general';
    }
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.store.shellStore.clearFullScreenSubpageBackHandler(this.subpageBackHandler);
  }

  @Monitor('store.hostSelectionEpoch')
  onGlobalHostSelectionChanged(_mon: IMonitor): void {
    this.rootScopeEpoch += 1;
    const active = this.store.selectedHostId.trim();
    if (active.length > 0) {
      this.targetHostId = active;
    }
  }

  @Computed
  get resolvedHostId(): string {
    if (this.targetHostId.length > 0) {
      for (let i = 0; i < this.store.hosts.length; i++) {
        if (this.store.hosts[i].host_id === this.targetHostId) {
          return this.targetHostId;
        }
      }
    }
    if (this.store.selectedHostId.length > 0) {
      return this.store.selectedHostId;
    }
    return this.store.hosts.length > 0 ? this.store.hosts[0].host_id : '';
  }

  @Computed
  get effectiveLanguage(): 'en' | 'zh_CN' | 'ja_JP' {
    return resolveEffectiveOrbitLanguage(this.store.appLanguage);
  }

  @Computed
  get hostChipEntries(): SettingsHostChipEntry[] {
    const hosts = this.store.hosts;
    const peerNames: string[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      peerNames.push(hosts[i].display_name);
    }
    const entries: SettingsHostChipEntry[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      const host = hosts[i];
      const compact = formatCompactSidebarHostLabel(host.display_name, peerNames);
      entries.push({
        hostId: host.host_id,
        displayName: host.display_name,
        compactLabel: compact.length > 0 ? compact : host.display_name
      });
    }
    return entries;
  }

  @Computed
  get searchHits(): OrbitSettingsSearchHit[] {
    return searchOrbitSettings(this.searchQuery, this.store.hosts.length > 0, true);
  }

  @Computed
  get localizedSearchHits(): LocalizedSettingsSearchHit[] {
    const hits = this.searchHits;
    const effective = this.effectiveLanguage;
    const out: LocalizedSettingsSearchHit[] = [];
    for (let i = 0; i < hits.length; i += 1) {
      const entry = hits[i].entry;
      out.push({
        id: entry.id,
        destination: entry.destination,
        focusKey: entry.focusKey,
        title: localizeSettingsSearchTitleForEffective(entry, effective),
        group: localizeSettingsSearchGroupForEffective(entry, effective)
      });
    }
    return out;
  }

  private pushDestination(
    dest: OrbitSettingsDestinationId,
    focusKey: string = '',
    replaceInSplit: boolean = false
  ): void {
    const param: OrbitSettingsNavParam = {
      hostId: this.resolvedHostId,
      focusKey: focusKey
    };
    if (this.isSplitMode && replaceInSplit) {
      if (this.activeDestinationName === dest && this.navPathStack.size() === 1) {
        return;
      }
      if (this.navPathStack.size() > 1) {
        this.navPathStack.clear(false);
        this.navPathStack.pushPath({ name: dest, param: param }, false);
      } else if (this.navPathStack.size() === 1) {
        this.navPathStack.replacePath({ name: dest, param: param }, false);
      } else {
        this.navPathStack.pushPath({ name: dest, param: param }, false);
      }
    } else {
      this.navPathStack.pushPath({ name: dest, param: param });
    }
    this.activeDestinationName = dest;
    this.store.triggerHapticPreset('selection');
  }

  private pushHostDetail(hostId: string): void {
    this.inspectedHostId = hostId;
    const param: OrbitSettingsNavParam = {
      hostId: hostId,
      focusKey: 'host_detail'
    };
    this.navPathStack.pushPath({ name: 'host_detail', param: param });
    this.activeDestinationName = 'host_detail';
    this.store.triggerHapticPreset('selection');
  }

  private appearanceSummaryResource(): Resource {
    if (this.store.themeMode === 'light') {
      return $r('app.string.settings_appearance_light');
    }
    if (this.store.themeMode === 'dark') {
      return $r('app.string.settings_appearance_dark');
    }
    return $r('app.string.settings_appearance_system');
  }

  private languageSummaryResource(): Resource {
    if (this.store.appLanguage === 'en') {
      return $r('app.string.settings_lang_en');
    }
    if (this.store.appLanguage === 'zh_CN') {
      return $r('app.string.settings_lang_zh');
    }
    if (this.store.appLanguage === 'ja_JP') {
      return $r('app.string.settings_lang_ja');
    }
    return $r('app.string.settings_lang_system');
  }

  private cloudSyncSummaryResource(): Resource {
    const st = this.store.cloudSyncStatus;
    if (st === null || st.state === 'signed_out') {
      return $r('app.string.settings_sync_not_connected');
    }
    if (st.state === 'locked') {
      return $r('app.string.settings_sync_locked');
    }
    if (st.state === 'syncing') {
      return $r('app.string.settings_sync_syncing');
    }
    if (st.state === 'error') {
      return $r('app.string.settings_sync_error');
    }
    return $r('app.string.settings_sync_connected');
  }

  private resolveRowSubtitle(dest: OrbitSettingsDestinationId, fallback: Resource | string): Resource | string {
    if (dest === 'general') {
      return this.languageSummaryResource();
    }
    if (dest === 'appearance') {
      return this.appearanceSummaryResource();
    }
    if (dest === 'notifications') {
      return this.store.pushPrefs.enabled
        ? $r('app.string.settings_state_enabled')
        : $r('app.string.settings_state_off');
    }
    if (dest === 'hosts') {
      return $r('app.string.settings_hosts_count_summary', this.store.hosts.length);
    }
    if (dest === 'cloud_sync') {
      return this.cloudSyncSummaryResource();
    }
    if (dest === 'archived_sessions') {
      const count = this.store.totalArchivedSessionsCount();
      return count > 0
        ? $r('app.string.settings_archived_count_summary', count)
        : $r('app.string.settings_archived_empty_summary');
    }
    return fallback;
  }

  @Builder
  private renderNavRow(
    symbol: Resource,
    title: Resource,
    subtitle: Resource | string,
    dest: OrbitSettingsDestinationId
  ) {
    ListItem() {
      Row({ space: OrbitTokens.SPACE_MD }) {
        Row() {
          SymbolGlyph(symbol)
            .fontSize(OrbitTokens.SIDEBAR_SYMBOL_SIZE)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([
              this.isMasterDestinationSelected(dest)
                ? ORBIT_COLOR.accentPrimary
                : ORBIT_COLOR.iconPrimary
            ])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
        }
        .width(NAV_ICON_SLOT_VP)
        .justifyContent(FlexAlign.Center)
        .flexShrink(0)

        Column({ space: 2 }) {
          Text(title)
            .attributeModifier(
              orbitTextSubhead(
                this.isMasterDestinationSelected(dest)
                  ? ORBIT_COLOR.accentPrimary
                  : ORBIT_COLOR.fgPrimary,
                FontWeight.Medium
              )
            )
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.resolveRowSubtitle(dest, subtitle))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .constraintSize({ minWidth: 0 })
        .clip(true)
        .layoutWeight(1)

        if (!this.isSplitMode) {
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.fgMuted])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
            .flexShrink(0)
        }
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)
      .focusable(true)
      .attributeModifier(
        orbitInteractiveRowBg(
          this.isMasterDestinationSelected(dest)
            ? ORBIT_COLOR.accentPrimarySoft
            : Color.Transparent,
          ORBIT_COLOR.headerBtnPressed
        )
      )
      .hoverEffect(HoverEffect.Highlight)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilitySelected(this.isMasterDestinationSelected(dest))
      .onClick((): void => {
        if (!this.pageMounted) {
          return;
        }
        dismissHarmonyKeyboard(this.getUIContext());
        this.pushDestination(dest, dest, true);
      })
    }
  }

  @Builder
  private renderSearchBar() {
    Search({
      value: this.searchQuery,
      placeholder: $r('app.string.settings_search_placeholder')
    })
      .attributeModifier(orbitSearchIcons(ORBIT_COLOR))
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .backgroundColor(ORBIT_COLOR.listCard)
      .placeholderColor(ORBIT_COLOR.fgMuted)
      .fontColor(ORBIT_COLOR.fgPrimary)
      .textFont({ size: OrbitTokens.FONT_SUBHEAD })
      .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD })
      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
      .margin(0)
      .accessibilityText($r('app.string.settings_search_a11y'))
      .onChange((val: string): void => {
        if (!this.pageMounted) {
          return;
        }
        this.searchQuery = val;
      })
      .onSubmit((_val: string): void => {
        dismissHarmonyKeyboard(this.getUIContext());
      })
  }

  @Builder
  private renderHostScopeSelector() {
    if (this.hostChipEntries.length > 1) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Text($r('app.string.settings_target_host_label'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .padding({ left: OrbitTokens.SPACE_XS })

        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            ForEach(
              this.hostChipEntries,
              (entry: SettingsHostChipEntry): void => {
                Button(entry.compactLabel, { type: ButtonType.Capsule, stateEffect: true })
                  .attributeModifier(
                    orbitButtonMeta(
                      this.resolvedHostId === entry.hostId
                        ? ORBIT_COLOR.onAccent
                        : ORBIT_COLOR.fgSecondary,
                      this.resolvedHostId === entry.hostId
                        ? ORBIT_COLOR.accentPrimaryFill
                        : ORBIT_COLOR.listCard
                    )
                  )
                  .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: 200 })
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: 6,
                    bottom: 6
                  })
                  .accessibilityText(entry.displayName)
                  .accessibilitySelected(this.resolvedHostId === entry.hostId)
                  .onClick((): void => {
                    if (!this.pageMounted) {
                      return;
                    }
                    this.targetHostId = entry.hostId;
                    this.rootScopeEpoch += 1;
                    this.store.triggerHapticPreset('selection');
                  })
              },
              (entry: SettingsHostChipEntry): string => `sthost_${entry.hostId}_${entry.displayName}`
            )
          }
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .margin({ top: OrbitTokens.SPACE_SM })
    }
  }

  @Builder
  private renderFullScreenHeader() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_MD }) {
        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.chevron_backward'),
          iconColor: ORBIT_COLOR.iconPrimary,
          accessibilityLabel: $r('app.string.action_close'),
          onAction: (): void => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.onClose();
          }
        })

        Text($r('app.string.nav_settings'))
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
        right: OrbitTokens.SPACE_LG + (this.isSplitMode ? 0 : this.store.safeRightVp)
      })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
  }

  @Builder
  private renderRootSettings() {
    Column({ space: 0 }) {
      this.renderFullScreenHeader()

      List({ space: 0 }) {
      // Search Bar
      ListItem() {
        this.renderSearchBar()
      }
      .margin({ bottom: OrbitTokens.SPACE_XS })

      if (this.searchQuery.trim().length > 0) {
        if (this.localizedSearchHits.length === 0) {
          ListItem() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Text($r('app.string.settings_search_empty'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              Button($r('app.string.settings_search_clear'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.subtleSurface)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: 6,
                  bottom: 6
                })
                .accessibilityText($r('app.string.settings_search_clear_a11y'))
                .onClick((): void => {
                  if (!this.pageMounted) {
                    return;
                  }
                  this.searchQuery = '';
                  this.store.triggerHapticPreset('selection');
                })
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_XL)
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_XL)
            .alignItems(HorizontalAlign.Center)
          }
          .margin({ top: OrbitTokens.SPACE_MD })
        } else {
          ListItemGroup() {
            ForEach(
              this.localizedSearchHits,
              (hit: LocalizedSettingsSearchHit): void => {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Column({ space: 2 }) {
                      Text(hit.title)
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(2)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(hit.group)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    SymbolGlyph($r('sys.symbol.chevron_right'))
                      .fontSize(14)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([ORBIT_COLOR.fgMuted])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .accessibilityLevel('no')
                      .flexShrink(0)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .alignItems(VerticalAlign.Center)
                  .focusable(true)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .onClick((): void => {
                    if (!this.pageMounted) {
                      return;
                    }
                    dismissHarmonyKeyboard(this.getUIContext());
                    if (hit.destination === 'host_detail') {
                      if (this.resolvedHostId.length > 0) {
                        this.pushHostDetail(this.resolvedHostId);
                      } else {
                        this.pushDestination('hosts', 'hosts', true);
                      }
                    } else {
                      this.pushDestination(hit.destination, hit.focusKey, true);
                    }
                  })
                }
              },
              (hit: LocalizedSettingsSearchHit): string => `shit_${hit.id}_${hit.title}`
            )
          }
          .margin({ top: OrbitTokens.SPACE_SM })
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_XL)
          .clip(true)
          .divider({
            strokeWidth: OrbitTokens.HAIRLINE,
            color: ORBIT_COLOR.hairline,
            startMargin: OrbitTokens.SPACE_LG,
            endMargin: OrbitTokens.SPACE_LG
          })
        }
      } else {
        ListItem() {
          this.renderHostScopeSelector()
        }

        // Group 1: Preferences
        ListItem() {
          OrbitSectionHeader({ title: $r('app.string.settings_group_preferences'), isFirst: true })
        }

        ListItemGroup() {
          this.renderNavRow(
            $r('sys.symbol.slider_horizontal_2'),
            $r('app.string.settings_item_general'),
            '',
            'general'
          )
          this.renderNavRow(
            $r('sys.symbol.paintpalette'),
            $r('app.string.settings_item_appearance'),
            '',
            'appearance'
          )
          this.renderNavRow(
            $r('sys.symbol.bell'),
            $r('app.string.settings_item_notifications'),
            '',
            'notifications'
          )
        }
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_XL)
        .clip(true)
        .divider({
          strokeWidth: OrbitTokens.HAIRLINE,
          color: ORBIT_COLOR.hairline,
          startMargin: NAV_ROW_DIVIDER_START_VP,
          endMargin: OrbitTokens.SPACE_LG
        })

        // Group 2: Fleet & Sync
        ListItem() {
          OrbitSectionHeader({ title: $r('app.string.settings_group_fleet_sync') })
        }

        ListItemGroup() {
          this.renderNavRow(
            $r('sys.symbol.externaldrive'),
            $r('app.string.settings_item_hosts'),
            '',
            'hosts'
          )
          this.renderNavRow(
            $r('sys.symbol.cloud'),
            $r('app.string.settings_item_cloud_sync'),
            '',
            'cloud_sync'
          )
          this.renderNavRow(
            $r('sys.symbol.archivebox'),
            $r('app.string.settings_item_archived'),
            '',
            'archived_sessions'
          )
        }
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_XL)
        .clip(true)
        .divider({
          strokeWidth: OrbitTokens.HAIRLINE,
          color: ORBIT_COLOR.hairline,
          startMargin: NAV_ROW_DIVIDER_START_VP,
          endMargin: OrbitTokens.SPACE_LG
        })

        // Group 3: Agents & Safety
        ListItem() {
          OrbitSectionHeader({ title: $r('app.string.settings_group_agents_safety') })
        }

        ListItemGroup() {
          this.renderNavRow(
            $r('sys.symbol.AI_person'),
            $r('app.string.settings_item_agents_models'),
            $r('app.string.settings_agents_models_subtitle'),
            'agents_models'
          )
          this.renderNavRow(
            $r('sys.symbol.checkmark_shield'),
            $r('app.string.settings_item_permissions_guardian'),
            $r('app.string.settings_permissions_subtitle'),
            'permissions_guardian'
          )
          this.renderNavRow(
            $r('sys.symbol.histogram'),
            $r('app.string.settings_item_usage_quotas'),
            $r('app.string.settings_usage_subtitle'),
            'usage_quotas'
          )
        }
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_XL)
        .clip(true)
        .divider({
          strokeWidth: OrbitTokens.HAIRLINE,
          color: ORBIT_COLOR.hairline,
          startMargin: NAV_ROW_DIVIDER_START_VP,
          endMargin: OrbitTokens.SPACE_LG
        })

        // Group 4: Context & Extensions
        ListItem() {
          OrbitSectionHeader({ title: $r('app.string.settings_group_context_extensions') })
        }

        ListItemGroup() {
          this.renderNavRow(
            $r('sys.symbol.link'),
            $r('app.string.settings_item_mcp'),
            $r('app.string.settings_mcp_subtitle'),
            'mcp'
          )
          this.renderNavRow(
            $r('sys.symbol.book_pages'),
            $r('app.string.settings_item_skills'),
            $r('app.string.settings_skills_subtitle'),
            'skills'
          )
          this.renderNavRow(
            $r('sys.symbol.AI_memory'),
            $r('app.string.settings_item_memory'),
            $r('app.string.settings_memory_subtitle'),
            'memory'
          )
          this.renderNavRow(
            $r('sys.symbol.puzzle'),
            $r('app.string.settings_item_plugins'),
            $r('app.string.settings_plugins_subtitle'),
            'plugins'
          )
          this.renderNavRow(
            $r('sys.symbol.lock'),
            $r('app.string.settings_item_sandbox'),
            $r('app.string.settings_sandbox_subtitle'),
            'sandbox'
          )
        }
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_XL)
        .clip(true)
        .divider({
          strokeWidth: OrbitTokens.HAIRLINE,
          color: ORBIT_COLOR.hairline,
          startMargin: NAV_ROW_DIVIDER_START_VP,
          endMargin: OrbitTokens.SPACE_LG
        })
      }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .layoutWeight(1)
      .padding({
        left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
        right: OrbitTokens.SPACE_LG + (this.isSplitMode ? 0 : this.store.safeRightVp),
        top: OrbitTokens.SPACE_XS,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_MD
          : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
      })
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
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
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
  }

  @Builder
  private buildNavDestination(name: string, param: Object | null) {
    if (name === 'general') {
      OrbitSettingsGeneralPage()
    } else if (name === 'appearance') {
      OrbitSettingsAppearancePage()
    } else if (name === 'notifications') {
      OrbitSettingsNotificationsPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    } else if (name === 'hosts') {
      OrbitSettingsHostsPage({
        onSelectHostDetail: (hostId: string) => {
          this.pushHostDetail(hostId);
        },
        onOpenPairHost: () => {
          this.pushDestination('pair_host', 'pair_host');
        }
      })
    } else if (name === 'host_detail') {
      OrbitSettingsHostDetailPage({
        hostId: (param !== null && (param as OrbitSettingsNavParam).hostId !== undefined)
          ? (param as OrbitSettingsNavParam).hostId
          : this.inspectedHostId,
        onPopBack: () => {
          this.navPathStack.pop();
          this.syncActiveDestinationFromStack();
        }
      })
    } else if (name === 'pair_host') {
      OrbitSettingsPairHostPage({
        onPopBack: () => {
          this.navPathStack.pop();
          this.syncActiveDestinationFromStack();
        }
      })
    } else if (name === 'cloud_sync') {
      OrbitSettingsCloudSyncPage()
    } else if (name === 'archived_sessions') {
      OrbitSettingsArchivedSessionsPage()
    } else if (name === 'agents_models') {
      OrbitSettingsAgentsModelsPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    } else if (name === 'permissions_guardian') {
      OrbitSettingsPermissionsGuardianPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    } else if (name === 'usage_quotas') {
      OrbitSettingsUsageQuotasPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    } else if (name === 'mcp') {
      OrbitSettingsMcpPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    } else if (name === 'skills') {
      OrbitSettingsSkillsPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    } else if (name === 'memory') {
      OrbitSettingsMemoryPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    } else if (name === 'plugins') {
      OrbitSettingsPluginsPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    } else if (name === 'sandbox') {
      OrbitSettingsSandboxPage({
        hostId: this.resolvedHostId,
        rootEpoch: this.rootScopeEpoch
      })
    }
  }

  build() {
    Column({ space: 0 }) {
      // Status-bar / cutout clearance shared by Root Settings AND all 16 NavDestination subpages
      Column()
        .width('100%')
        .height(this.store.safeTopVp)
        .backgroundColor(ORBIT_COLOR.groupedCanvas)

      Navigation(this.navPathStack) {
        this.renderRootSettings()
      }
      .hideTitleBar(true)
      .mode(this.isSplitMode ? NavigationMode.Split : NavigationMode.Stack)
      .navBarWidth(340)
      .navBarWidthRange([280, 400])
      .minContentWidth(360)
      .navDestination(this.buildNavDestination)
      .width('100%')
      .layoutWeight(1)
      .backgroundColor(ORBIT_COLOR.groupedCanvas)
      .onAppear((): void => {
        this.applyInitialDestinationOnce();
      })

      // Synchronized keyboard avoidance spacer for full-screen Settings & all 16 subpages
      Column()
        .width('100%')
        .height(this.store.keyboardHeightVp)
        .backgroundColor(ORBIT_COLOR.groupedCanvas)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
