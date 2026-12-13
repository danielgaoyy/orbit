import {
  ProviderModelCatalogDto,
  basenameOfPath,
  formatCompactRelativeTime,
  formatProviderLabel
} from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { ArchivedSessionEntryDto, OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitSearchIconModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitSearchIcons,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitSheetHeader,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import {
  OrbitAgentListItem,
  mapAgentCardToListStatus,
  resolveAgentEffortDisplay,
  resolveCompactAgentModelLabel
} from '../common/OrbitAgentListItem';

const EMPTY_PROVIDER_CATALOGS: ProviderModelCatalogDto[] = [];

interface ArchivedSessionRowVm {
  key: string;
  entry: ArchivedSessionEntryDto;
  hostId: string;
  agentId: string;
  title: string;
  status: string;
  provider: string;
  modelLabel: string;
  effortLabel: string;
  agentLabel: string;
  secondaryMeta: string;
  titleTrailingText: string;
}

@ComponentV2
export struct ArchivedSessionsSheet {
  @Event onClose: () => void = (): void => {};
  @Local private searchQuery: string = '';
  private readonly searchIconsMod: OrbitSearchIconModifier = orbitSearchIcons(ORBIT_COLOR);
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToDisappear(): void {
    this.store.shellStore.setTextInputFocused(false);
  }

  @Computed
  get archivedList(): ArchivedSessionEntryDto[] {
    return this.store.allArchivedSessions();
  }

  @Computed
  get filteredArchivedRows(): ArchivedSessionRowVm[] {
    const _rev = this.store.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return [];
    }
    const list = this.archivedList;
    const q = this.searchQuery.trim().toLowerCase();
    const multiHost = this.store.hosts.length > 1;
    const seen: Map<string, number> = new Map<string, number>();
    const out: ArchivedSessionRowVm[] = [];
    for (let i = 0; i < list.length; i++) {
      const entry = list[i];
      const ag = entry.agent;
      const providerLabel = formatProviderLabel(ag.provider);
      if (
        q.length > 0 &&
        !ag.title.toLowerCase().includes(q) &&
        !ag.cwd.toLowerCase().includes(q) &&
        !entry.hostName.toLowerCase().includes(q) &&
        !providerLabel.toLowerCase().includes(q)
      ) {
        continue;
      }
      const catalogs = this.store.fleetStore.getCachedHostDetail(entry.hostId)?.provider_catalogs ?? EMPTY_PROVIDER_CATALOGS;
      const folder = basenameOfPath(ag.cwd);
      const secondaryMeta = multiHost && entry.hostName.trim().length > 0
        ? (folder.length > 0 ? `${entry.hostName} · ${folder}` : entry.hostName)
        : folder;
      const trimmedTitle = ag.title.trim();
      const baseKey = `arch_${entry.hostId}_${ag.agent_id}`;
      const dupCount = seen.get(baseKey) ?? 0;
      seen.set(baseKey, dupCount + 1);
      out.push({
        key: dupCount === 0 ? baseKey : `${baseKey}#${dupCount}`,
        entry: entry,
        hostId: entry.hostId,
        agentId: ag.agent_id,
        title: trimmedTitle.length > 0 ? ag.title : providerLabel,
        status: mapAgentCardToListStatus(ag),
        provider: ag.provider,
        modelLabel: resolveCompactAgentModelLabel(ag, catalogs),
        effortLabel: resolveAgentEffortDisplay(ag),
        agentLabel: providerLabel,
        secondaryMeta: secondaryMeta,
        titleTrailingText: formatCompactRelativeTime(ag.updated_at_rfc3339)
      });
    }
    return out;
  }

  private confirmPermanentDelete(entry: ArchivedSessionEntryDto): void {
    const agent = entry.agent;
    const targetHostId = entry.hostId;
    const label = agent.title.trim().length > 0 ? agent.title.trim() : formatProviderLabel(agent.provider);
    this.getUIContext().showAlertDialog({
      title: $r('app.string.archived_delete_title', label),
      message: $r('app.string.archived_delete_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: this.store.palette.fgSecondary,
        action: (): void => {
          // Dismissed
        }
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: this.store.palette.statusDanger,
        action: (): void => {
          this.store.deleteSessionPermanently(agent.agent_id, targetHostId);
        }
      }
    });
  }

  @Builder
  private renderArchivedSwipeActions(row: ArchivedSessionRowVm) {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.arrow_counterclockwise'))
          .fontSize(18)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([this.store.palette.onAccent])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(this.store.palette.accentPrimaryFill)
      .accessibilityText($r('app.string.archived_restore_action'))
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.store.unarchiveSession(row.agentId, row.hostId);
      })

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.trash'))
          .fontSize(18)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([this.store.palette.onAccent])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(this.store.palette.statusDanger)
      .accessibilityText($r('app.string.archived_delete_a11y'))
      .onClick((): void => {
        this.store.triggerHapticPreset('warning');
        this.confirmPermanentDelete(row.entry);
      })
    }
    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_XS })
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.archived_title'),
        subtitle: this.store.hosts.length > 1
          ? $r('app.string.archived_subtitle_fleet_count', this.archivedList.length)
          : $r('app.string.archived_subtitle_count', this.archivedList.length),
        onClose: (): void => {
          this.store.shellStore.setTextInputFocused(false);
          dismissHarmonyKeyboard(this.getUIContext());
          this.onClose();
        }
      })

      Column({ space: OrbitTokens.SPACE_MD }) {
        if (this.archivedList.length > 0) {
          Search({ value: this.searchQuery, placeholder: $r('app.string.archived_search_placeholder') })
            .attributeModifier(this.searchIconsMod)
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .backgroundColor(this.store.palette.listCard)
            .placeholderColor(this.store.palette.fgMuted)
            .fontColor(this.store.palette.fgPrimary)
            .textFont({ size: OrbitTokens.FONT_SUBHEAD })
            .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD })
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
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
        }

        if (this.archivedList.length === 0) {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              SymbolGlyph($r('sys.symbol.archivebox'))
                .fontSize(28)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([this.store.palette.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text($r('app.string.archived_empty_title'))
                .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                .textAlign(TextAlign.Center)
              Text($r('app.string.archived_empty_hint'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .constraintSize({ minHeight: '100%' })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        } else if (this.filteredArchivedRows.length === 0) {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              SymbolGlyph($r('sys.symbol.magnifyingglass'))
                .fontSize(28)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([this.store.palette.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text($r('app.string.search_no_results'))
                .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .constraintSize({ minHeight: '100%' })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        } else {
          List({ space: OrbitTokens.SPACE_SM }) {
            Repeat<ArchivedSessionRowVm>(this.filteredArchivedRows)
              .each((ri: RepeatItem<ArchivedSessionRowVm>): void => {
                ListItem() {
                  Column({ space: 0 }) {
                    OrbitAgentListItem({
                      variant: 'row',
                      title: ri.item.title,
                      status: ri.item.status,
                      avatarSeedKey: ri.item.agentId,
                      provider: ri.item.provider,
                      modelLabel: ri.item.modelLabel,
                      effortLabel: ri.item.effortLabel,
                      agentLabel: ri.item.agentLabel,
                      secondaryMeta: ri.item.secondaryMeta,
                      titleTrailingText: ri.item.titleTrailingText,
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
                        .padding({
                          left: OrbitTokens.SPACE_MD,
                          right: OrbitTokens.SPACE_MD,
                          top: OrbitTokens.SPACE_SM,
                          bottom: OrbitTokens.SPACE_SM
                        })
                        .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                        .onClick((): void => {
                          this.store.unarchiveSession(ri.item.agentId, ri.item.hostId);
                        })

                      Button({ type: ButtonType.Circle, stateEffect: true }) {
                        SymbolGlyph($r('sys.symbol.trash'))
                          .fontSize(16)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([this.store.palette.statusDanger])
                          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      }
                      .width(OrbitTokens.HIT_COMPACT)
                      .height(OrbitTokens.HIT_COMPACT)
                      .padding(0)
                      .backgroundColor(Color.Transparent)
                      .accessibilityText($r('app.string.archived_delete_a11y'))
                      .onClick((): void => {
                        this.confirmPermanentDelete(ri.item.entry);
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
                  .borderRadius(OrbitTokens.RADIUS_XL)
                  .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                  .clip(true)
                }
                .swipeAction({
                  end: {
                    builder: (): void => {
                      this.renderArchivedSwipeActions(ri.item);
                    }
                  }
                })
              })
              .key((row: ArchivedSessionRowVm): string => row.key)
              .virtualScroll({ totalCount: this.filteredArchivedRows.length })
          }
          .width('100%')
          .layoutWeight(1)
          .cachedCount(6)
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
      .layoutWeight(1)
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_MD,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_MD
          : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.groupedCanvas)
  }
}
