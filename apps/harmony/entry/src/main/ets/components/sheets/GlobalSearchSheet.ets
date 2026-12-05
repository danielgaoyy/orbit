import {
  ConversationSearchHitDto,
  formatCompactRelativeTime
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitSearchIconModifier,
  OrbitSurfaceModifier,
  OrbitTokens,
  orbitButtonSubhead,
  orbitSearchIcons,
  orbitTextBody,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';

interface GlobalSearchHitRowVm {
  key: string;
  hit: ConversationSearchHitDto;
  displayTitle: string;
  relativeTime: string;
  trimmedSnippet: string;
}

const LOCAL_SEARCH_DEBOUNCE_MS: number = 180;

@ComponentV2
export struct GlobalSearchSheet {
  @Local private queryText: string = '';

  private searchDebounceTimerId: number = -1;
  private readonly searchIconsMod: OrbitSearchIconModifier = orbitSearchIcons(ORBIT_COLOR);
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.queryText = this.store.globalSearchQuery;
  }

  aboutToDisappear(): void {
    this.clearSearchDebounce();
    this.store.shellStore.setTextInputFocused(false);
  }

  private clearSearchDebounce(): void {
    if (this.searchDebounceTimerId !== -1) {
      clearTimeout(this.searchDebounceTimerId);
      this.searchDebounceTimerId = -1;
    }
  }

  private resetRemoteSearchIndicators(): void {
    this.store.globalSearchBusy = false;
    this.store.globalSearchRemoteQueried = 0;
    this.store.globalSearchRemoteFailed = 0;
  }

  private handleQueryChange(val: string): void {
    if (val === this.queryText && val === this.store.globalSearchQuery) {
      return;
    }
    this.queryText = val;
    this.clearSearchDebounce();
    if (val.trim().length === 0) {
      this.store.runLocalGlobalSearch(val);
      return;
    }
    if (
      this.store.globalSearchBusy ||
      this.store.globalSearchRemoteQueried > 0 ||
      this.store.globalSearchRemoteFailed > 0
    ) {
      this.resetRemoteSearchIndicators();
    }
    this.searchDebounceTimerId = setTimeout((): void => {
      this.searchDebounceTimerId = -1;
      this.store.runLocalGlobalSearch(val);
      this.resetRemoteSearchIndicators();
    }, LOCAL_SEARCH_DEBOUNCE_MS);
  }

  private triggerRemoteSearch(query: string): void {
    this.clearSearchDebounce();
    dismissHarmonyKeyboard(this.getUIContext());
    this.queryText = query;
    void this.store.runRemoteGlobalSearch(query);
  }

  @Computed
  get cardSurfaceMod(): OrbitSurfaceModifier {
    return OrbitTheme.raisedCard(this.store.palette);
  }

  @Computed
  get searchHitRows(): GlobalSearchHitRowVm[] {
    const hits = this.store.globalSearchHits;
    const seen: Map<string, number> = new Map<string, number>();
    const out: GlobalSearchHitRowVm[] = [];
    for (let i = 0; i < hits.length; i++) {
      const hit = hits[i];
      const baseKey = `${hit.host_id}:${hit.agent_id}:${hit.seq}:${hit.turn_id ?? ''}:${hit.role}`;
      const dupCount = seen.get(baseKey) ?? 0;
      seen.set(baseKey, dupCount + 1);
      const trimmedTitle = hit.title.trim();
      out.push({
        key: dupCount === 0 ? baseKey : `${baseKey}#${dupCount}`,
        hit: hit,
        displayTitle: trimmedTitle.length > 0 ? trimmedTitle : hit.project_name,
        relativeTime: hit.updated_at_rfc3339.length > 0
          ? formatCompactRelativeTime(hit.updated_at_rfc3339)
          : '',
        trimmedSnippet: hit.snippet.trim()
      });
    }
    return out;
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.search_title'),
        subtitle: this.store.globalSearchRemoteQueried > 0
          ? $r('app.string.search_subtitle_hits', this.store.globalSearchHits.length, this.store.globalSearchRemoteQueried)
          : $r('app.string.search_subtitle_hosts', this.store.hosts.length),
        onClose: (): void => {
          this.clearSearchDebounce();
          this.store.shellStore.setTextInputFocused(false);
          dismissHarmonyKeyboard(this.getUIContext());
          this.store.showGlobalSearchSheet = false;
        }
      })

      Column({ space: OrbitTokens.SPACE_SM }) {
        Search({ value: this.queryText, placeholder: $r('app.string.search_placeholder') })
          .attributeModifier(this.searchIconsMod)
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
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
            this.handleQueryChange(val);
          })
          .onSubmit((val: string): void => {
            this.triggerRemoteSearch(val);
          })

        Row({ space: OrbitTokens.SPACE_SM }) {
          Button($r('app.string.search_remote_action'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_SM,
              bottom: OrbitTokens.SPACE_SM
            })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .flexShrink(0)
            .enabled(!this.store.globalSearchBusy && this.queryText.trim().length > 0)
            .onClick((): void => {
              this.triggerRemoteSearch(this.queryText);
            })

          if (this.store.globalSearchBusy) {
            OrbitSpinner({
              spinnerSize: 14,
              tone: 'secondary'
            })
          }

          Blank()

          if (this.store.globalSearchRemoteFailed > 0) {
            Text($r('app.string.search_hosts_unreachable', this.store.globalSearchRemoteFailed))
              .attributeModifier(orbitTextMeta(this.store.palette.statusWarning))
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.queryText.trim().length === 0) {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              SymbolGlyph($r('sys.symbol.magnifyingglass'))
                .fontSize(28)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([this.store.palette.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text($r('app.string.search_empty_hint'))
                .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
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
        } else if (this.searchHitRows.length === 0 && !this.store.globalSearchBusy) {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              SymbolGlyph($r('sys.symbol.magnifyingglass'))
                .fontSize(28)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([this.store.palette.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text($r('app.string.search_no_results'))
                .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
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
            Repeat<GlobalSearchHitRowVm>(this.searchHitRows)
              .each((ri: RepeatItem<GlobalSearchHitRowVm>): void => {
                ListItem() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Column({ space: OrbitTokens.SPACE_XS }) {
                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Text(ri.item.displayTitle)
                          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .layoutWeight(1)

                        if (ri.item.relativeTime.length > 0) {
                          Text(ri.item.relativeTime)
                            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                            .fontFeature('"tnum" 1')
                            .maxLines(1)
                            .flexShrink(0)
                        }
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)

                      Row({ space: OrbitTokens.SPACE_XS }) {
                        Text(ri.item.hit.host_name)
                          .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .ellipsisMode(EllipsisMode.CENTER)
                          .constraintSize({ maxWidth: 120 })
                          .flexShrink(1)
                          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                          .backgroundColor(this.store.palette.subtleSurface)
                          .borderRadius(OrbitTokens.RADIUS_XS)

                        if (ri.item.hit.project_name.length > 0) {
                          Text(ri.item.hit.project_name)
                            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .ellipsisMode(EllipsisMode.CENTER)
                            .layoutWeight(1)
                        } else {
                          Blank()
                        }

                        if (ri.item.hit.is_remote) {
                          Text($r('app.string.search_badge_remote'))
                            .attributeModifier(orbitTextMeta(this.store.palette.statusRelay, FontWeight.Medium))
                            .maxLines(1)
                            .flexShrink(0)
                            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                            .backgroundColor(this.store.palette.statusRelaySoft)
                            .borderRadius(OrbitTokens.RADIUS_XS)
                        }

                        if (ri.item.hit.is_unloaded) {
                          Text($r('app.string.search_badge_earlier_history'))
                            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                            .maxLines(1)
                            .flexShrink(0)
                        }
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)

                      if (ri.item.trimmedSnippet.length > 0) {
                        Text(ri.item.trimmedSnippet)
                          .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                          .maxLines(3)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .width('100%')
                      }
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_LG)
                  .attributeModifier(this.cardSurfaceMod)
                  .accessibilityGroup(true)
                  .onClick((): void => {
                    this.clearSearchDebounce();
                    this.store.shellStore.setTextInputFocused(false);
                    dismissHarmonyKeyboard(this.getUIContext());
                    this.store.jumpToSearchHit(ri.item.hit);
                  })
                }
              })
              .key((row: GlobalSearchHitRowVm): string => row.key)
              .virtualScroll({ totalCount: this.searchHitRows.length })
          }
          .width('100%')
          .layoutWeight(1)
          .cachedCount(8)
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
        top: OrbitTokens.SPACE_SM,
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
