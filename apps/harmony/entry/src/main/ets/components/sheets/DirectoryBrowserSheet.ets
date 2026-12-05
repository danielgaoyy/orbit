import {
  DirectoryEntryDto,
  DirectoryListingDto,
  DiscoveredProjectDto,
  HostCardDto,
  HostDetailDto,
  basenameOfPath,
  compactPath,
  cwdPathsEquivalent
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  resolveDirectoryBrowserCurrentPath
} from '../../model/OrbitDiffInspectorModel';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitSearchIconModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitSearchIcons,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitIcon,
  OrbitSectionHeader,
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource,
  resolveSelectedHost
} from '../common/OrbitCommonControls';

interface WorkspaceBreadcrumbItem {
  id: string;
  label: string;
  targetPath: string;
  isEllipsis: boolean;
  hasLeadingSlash: boolean;
  isLast: boolean;
}

interface DirectoryRepoRowVm {
  repo: DiscoveredProjectDto;
  compactRepoPath: string;
  isCurrent: boolean;
  branchLabel: string;
}

@ComponentV2
export struct DirectoryBrowserSheet {
  @Local filterQuery: string = '';
  @Local isEditingPath: boolean = false;
  @Local manualPathInput: string = '';

  private breadcrumbScroller: Scroller = new Scroller();
  private breadcrumbScrollTimerId: number = -1;
  private readonly searchIconsMod: OrbitSearchIconModifier = orbitSearchIcons(ORBIT_COLOR);
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private cancelBreadcrumbScrollTimer(): void {
    if (this.breadcrumbScrollTimerId !== -1) {
      clearTimeout(this.breadcrumbScrollTimerId);
      this.breadcrumbScrollTimerId = -1;
    }
  }

  private scheduleBreadcrumbScroll(delayMs: number): void {
    this.cancelBreadcrumbScrollTimer();
    if (this.isEditingPath) {
      return;
    }
    this.breadcrumbScrollTimerId = setTimeout((): void => {
      this.breadcrumbScrollTimerId = -1;
      if (!this.isEditingPath) {
        this.breadcrumbScroller.scrollEdge(Edge.End);
      }
    }, delayMs);
  }

  aboutToAppear(): void {
    this.scheduleBreadcrumbScroll(60);
  }

  aboutToDisappear(): void {
    this.cancelBreadcrumbScrollTimer();
    this.store.shellStore.setTextInputFocused(false);
  }

  @Monitor('currentPath')
  onCurrentPathChanged(_mon: IMonitor): void {
    this.scheduleBreadcrumbScroll(40);
  }

  @Computed
  get targetHostId(): string {
    const scoped = this.store.directoryBrowserHostId.trim();
    return scoped.length > 0 ? scoped : this.store.selectedHostId;
  }

  @Computed
  get activeHostCard(): HostCardDto | null {
    const target = this.targetHostId;
    if (target.length > 0) {
      const card = this.store.fleetStore.getHostById(target);
      if (card !== null) {
        return card;
      }
    }
    return resolveSelectedHost(this.store);
  }

  @Computed
  get targetHostDetail(): HostDetailDto | null {
    const _rev = this.store.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return null;
    }
    const target = this.targetHostId;
    if (target.length > 0) {
      return this.store.fleetStore.getCachedHostDetail(target);
    }
    return this.store.currentHostDetail;
  }

  @Computed
  get listing(): DirectoryListingDto | null {
    return this.targetHostDetail?.directory_listing ?? null;
  }

  @Computed
  get currentPath(): string {
    const l = this.listing;
    const hostFallbackCwd = this.store.getActiveCwdForHost(this.targetHostId);
    return resolveDirectoryBrowserCurrentPath(
      l !== null ? l.current_path : null,
      hostFallbackCwd.length > 0 ? hostFallbackCwd : '~'
    );
  }

  @Computed
  get normalizedFilter(): string {
    return this.filterQuery.trim().toLowerCase();
  }

  @Computed
  get filteredEntries(): DirectoryEntryDto[] {
    const l = this.listing;
    if (l === null) {
      return [];
    }
    const q = this.normalizedFilter;
    const out: DirectoryEntryDto[] = [];
    for (let i = 0; i < l.entries.length; i++) {
      const e = l.entries[i];
      if (q.length === 0 || e.name.toLowerCase().indexOf(q) >= 0) {
        out.push(e);
      }
    }
    return out;
  }

  @Computed
  get compactCurrentPath(): string {
    return compactPath(this.currentPath);
  }

  @Computed
  get filteredRepoRows(): DirectoryRepoRowVm[] {
    const repos = this.targetHostDetail?.discovered_projects ?? [];
    const q = this.normalizedFilter;
    const curPath = this.currentPath;
    const out: DirectoryRepoRowVm[] = [];
    for (let i = 0; i < repos.length; i++) {
      const r = repos[i];
      if (
        q.length === 0 ||
        r.name.toLowerCase().indexOf(q) >= 0 ||
        r.path.toLowerCase().indexOf(q) >= 0
      ) {
        out.push({
          repo: r,
          compactRepoPath: compactPath(r.path),
          isCurrent: cwdPathsEquivalent(r.path, curPath),
          branchLabel: r.git_branch !== null ? r.git_branch.trim() : ''
        });
      }
    }
    return out;
  }

  @Computed
  get breadcrumbs(): WorkspaceBreadcrumbItem[] {
    const raw = this.currentPath;
    if (raw === '~' || raw === '/') {
      return [{
        id: 'root',
        label: raw,
        targetPath: raw,
        isEllipsis: false,
        hasLeadingSlash: false,
        isLast: true
      }];
    }
    const items: WorkspaceBreadcrumbItem[] = [];
    const homeMatch = /^(\/(?:Users|home)\/[^/]+)(?:\/(.*))?$/.exec(raw);
    if (homeMatch !== null) {
      const homeRoot = homeMatch[1];
      const remainder = homeMatch[2] ?? '';
      items.push({
        id: 'home',
        label: '~',
        targetPath: homeRoot,
        isEllipsis: false,
        hasLeadingSlash: false,
        isLast: false
      });
      const parts = remainder.split('/').filter((s: string): boolean => s.length > 0);
      let accum = homeRoot;
      for (let i = 0; i < parts.length; i++) {
        const seg = parts[i];
        accum = `${accum}/${seg}`;
        items.push({
          id: `seg_${i}_${accum}`,
          label: seg,
          targetPath: accum,
          isEllipsis: false,
          hasLeadingSlash: false,
          isLast: false
        });
      }
    } else {
      const isAbs = raw.startsWith('/');
      const parts = raw.split('/').filter((s: string): boolean => s.length > 0);
      if (isAbs) {
        items.push({
          id: 'root',
          label: '/',
          targetPath: '/',
          isEllipsis: false,
          hasLeadingSlash: false,
          isLast: false
        });
      }
      let accum = '';
      for (let i = 0; i < parts.length; i++) {
        const seg = parts[i];
        accum = isAbs ? `${accum}/${seg}` : (accum.length > 0 ? `${accum}/${seg}` : seg);
        items.push({
          id: `seg_${i}_${accum}`,
          label: seg,
          targetPath: accum,
          isEllipsis: false,
          hasLeadingSlash: false,
          isLast: false
        });
      }
    }
    const visible: WorkspaceBreadcrumbItem[] = items.length > 4
      ? [
        items[0],
        {
          id: 'ellipsis',
          label: '…',
          targetPath: '',
          isEllipsis: true,
          hasLeadingSlash: false,
          isLast: false
        },
        items[items.length - 2],
        items[items.length - 1]
      ]
      : items;
    const finalized: WorkspaceBreadcrumbItem[] = [];
    for (let i = 0; i < visible.length; i++) {
      const cur = visible[i];
      finalized.push({
        id: cur.id,
        label: cur.label,
        targetPath: cur.targetPath,
        isEllipsis: cur.isEllipsis,
        hasLeadingSlash: i > 0 && visible[i - 1].label !== '/',
        isLast: i === visible.length - 1
      });
    }
    return finalized;
  }

  @Computed
  get isCurrentPinned(): boolean {
    const path = this.currentPath;
    const target = this.targetHostId;
    for (let i = 0; i < this.store.projects.length; i++) {
      const proj = this.store.projects[i];
      if (proj.host_id !== target) {
        continue;
      }
      for (let j = 0; j < proj.directories.length; j++) {
        if (cwdPathsEquivalent(proj.directories[j], path)) {
          return true;
        }
      }
    }
    return false;
  }

  @Computed
  get currentFolderName(): string {
    const p = this.currentPath;
    if (p === '~' || p === '/') {
      return p;
    }
    const name = basenameOfPath(p);
    return name.length > 0 ? name : p;
  }

  private submitManualPath(): void {
    const target = this.manualPathInput;
    this.store.shellStore.setTextInputFocused(false);
    this.isEditingPath = false;
    dismissHarmonyKeyboard(this.getUIContext());
    if (target.trim().length > 0) {
      this.filterQuery = '';
      this.store.browseDirectory(target, this.targetHostId);
      this.store.triggerHapticPreset('selection');
    }
    this.scheduleBreadcrumbScroll(40);
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.dir_choose_workspace'),
        subtitle: this.store.hosts.length > 1 && this.activeHostCard !== null
          ? this.activeHostCard.display_name
          : '',
        onClose: (): void => {
          this.store.shellStore.setTextInputFocused(false);
          dismissHarmonyKeyboard(this.getUIContext());
          this.store.showDirBrowser = false;
        }
      })

      // Top Path Trail / Manual Path + Native Search Filter
      Column({ space: OrbitTokens.SPACE_SM }) {
        if (this.isEditingPath) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_folder'),
              iconSize: 15,
              iconColor: this.store.palette.fgMuted
            })

            TextInput({
              placeholder: $r('app.string.dir_path_placeholder'),
              text: this.manualPathInput
            })
              .attributeModifier(
                orbitInputMono(
                  this.store.palette.fgPrimary,
                  this.store.palette.fgMuted,
                  Color.Transparent
                )
              )
              .layoutWeight(1)
              .constraintSize({ minHeight: 44 })
              .borderRadius(0)
              .padding({ left: 2, right: 2, top: 0, bottom: 0 })
              .onFocus((): void => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur((): void => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((val: string): void => {
                this.manualPathInput = val;
              })
              .onSubmit((): void => {
                this.submitManualPath();
              })

            Button($r('app.string.dir_go_action'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
              )
              .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .onClick((): void => {
                this.submitManualPath();
              })

            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(14)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([this.store.palette.iconSecondary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .width(OrbitTokens.CONTROL_SM)
            .height(OrbitTokens.CONTROL_SM)
            .padding(0)
            .backgroundColor(Color.Transparent)
            .accessibilityText($r('app.string.dir_cancel_path_a11y'))
            .onClick((): void => {
              this.store.shellStore.setTextInputFocused(false);
              dismissHarmonyKeyboard(this.getUIContext());
              this.isEditingPath = false;
              this.scheduleBreadcrumbScroll(40);
            })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_SM })
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_XL)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .alignItems(VerticalAlign.Center)
        } else {
          // Minimalist inline breadcrumb trail (no left back button, no segmented pills, plain current label)
          Row({ space: OrbitTokens.SPACE_XS }) {
            Stack({ alignContent: Alignment.End }) {
              Scroll(this.breadcrumbScroller) {
                Row({ space: 4 }) {
                  Repeat<WorkspaceBreadcrumbItem>(this.breadcrumbs)
                    .each((ri: RepeatItem<WorkspaceBreadcrumbItem>): void => {
                      Row({ space: 4 }) {
                        if (ri.item.hasLeadingSlash) {
                          Text('/')
                            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                            .opacity(0.55)
                        }
                        if (ri.item.isEllipsis) {
                          Text(ri.item.label)
                            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                            .padding({ left: 2, right: 2 })
                        } else if (ri.item.isLast) {
                          Text(ri.item.label)
                            .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                            .maxLines(1)
                            .padding({ left: 2, right: 2 })
                        } else {
                          Button(ri.item.label, { type: ButtonType.Normal, stateEffect: true })
                            .attributeModifier(
                              orbitButtonMeta(this.store.palette.fgSecondary, Color.Transparent)
                            )
                            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                            .padding({ left: 4, right: 4, top: 4, bottom: 4 })
                            .borderRadius(OrbitTokens.RADIUS_SM)
                            .onClick((): void => {
                              this.filterQuery = '';
                              this.store.browseDirectory(ri.item.targetPath, this.targetHostId);
                              this.store.triggerHapticPreset('selection');
                            })
                        }
                      }
                      .alignItems(VerticalAlign.Center)
                    })
                    .key((seg: WorkspaceBreadcrumbItem): string => seg.id)
                }
                .padding({ right: OrbitTokens.SPACE_MD })
                .alignItems(VerticalAlign.Center)
              }
              .align(Alignment.Start)
              .scrollable(ScrollDirection.Horizontal)
              .scrollBar(BarState.Off)
              .width('100%')
              .onAreaChange((oldArea: Area, newArea: Area): void => {
                if (!this.isEditingPath && oldArea.width !== newArea.width) {
                  this.breadcrumbScroller.scrollEdge(Edge.End);
                }
              })

              Row()
                .width(16)
                .height(32)
                .hitTestBehavior(HitTestMode.None)
                .linearGradient({
                  angle: 90,
                  colors: [
                    [$r('app.color.orbit_surface_grouped_transparent'), 0.0],
                    [this.store.palette.groupedCanvas, 1.0]
                  ]
                })
            }
            .layoutWeight(1)

            Button({ type: ButtonType.Circle, stateEffect: true }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_pencil'),
                iconSize: 15,
                iconColor: this.store.palette.iconSecondary
              })
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
            .padding(0)
            .backgroundColor(Color.Transparent)
            .accessibilityText($r('app.string.dir_enter_path_a11y'))
            .onClick((): void => {
              this.cancelBreadcrumbScrollTimer();
              this.manualPathInput = this.currentPath;
              this.isEditingPath = true;
              this.store.triggerHapticPreset('selection');
            })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .alignItems(VerticalAlign.Center)
        }

        Search({ value: this.filterQuery, placeholder: $r('app.string.dir_filter_placeholder') })
          .attributeModifier(this.searchIconsMod)
          .width('100%')
          .constraintSize({ minHeight: 44 })
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_XL)
          .placeholderColor(this.store.palette.fgMuted)
          .fontColor(this.store.palette.fgPrimary)
          .textFont({ size: OrbitTokens.FONT_SUBHEAD_RES })
          .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD_RES })
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .onFocus((): void => {
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur((): void => {
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string): void => {
            this.filterQuery = val;
          })
          .onSubmit((): void => {
            dismissHarmonyKeyboard(this.getUIContext());
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })

      // Native Grouped List with Repeat Virtualization
      List({ space: 0 }) {
          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.dir_folders_section'), isFirst: true })
          }

          ListItemGroup() {
            if (this.listing === null) {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  OrbitSpinner({
                    spinnerSize: 14,
                    tone: 'secondary'
                  })
                  Text($r('app.string.dir_loading'))
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgSecondary))
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Center)
              }
            } else if (this.filteredEntries.length === 0) {
              ListItem() {
                Row() {
                  Text(
                    this.normalizedFilter.length === 0
                      ? $r('app.string.dir_no_subfolders')
                      : $r('app.string.dir_no_matching_folders')
                  )
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Center)
              }
            } else {
              Repeat<DirectoryEntryDto>(this.filteredEntries)
                .each((ri: RepeatItem<DirectoryEntryDto>): void => {
                  ListItem() {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: 10 }) {
                        Row() {
                          OrbitIcon({
                            icon: ri.item.is_git_repo
                              ? $r('app.media.ic_lucide_folder_git_2')
                              : $r('app.media.ic_lucide_folder'),
                            iconSize: 16,
                            iconColor: ri.item.is_git_repo
                              ? this.store.palette.accentPrimary
                              : this.store.palette.iconSecondary
                          })
                        }
                        .width(20)
                        .justifyContent(FlexAlign.Center)

                        Text(ri.item.name)
                          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Normal))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .flexShrink(1)

                        if (ri.item.is_git_repo) {
                          Text($r('app.string.dir_git_badge'))
                            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                            .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                            .borderRadius(OrbitTokens.RADIUS_SM)
                            .backgroundColor(this.store.palette.subtleSurface)
                        }

                        Blank()

                        OrbitIcon({
                          icon: $r('app.media.ic_lucide_chevron_right'),
                          iconSize: 13,
                          iconColor: this.store.palette.fgMuted
                        })
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                    .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                    .backgroundColor(Color.Transparent)
                    .onClick((): void => {
                      this.store.shellStore.setTextInputFocused(false);
                      dismissHarmonyKeyboard(this.getUIContext());
                      this.filterQuery = '';
                      this.store.browseDirectory(ri.item.path, this.targetHostId);
                      this.store.triggerHapticPreset('selection');
                    })
                  }
                })
                .key((entry: DirectoryEntryDto): string => entry.path)
                .virtualScroll({ totalCount: this.filteredEntries.length })
            }
          }
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .clip(true)
          .divider({
            strokeWidth: OrbitTokens.HAIRLINE,
            color: this.store.palette.hairline,
            startMargin: 46,
            endMargin: OrbitTokens.SPACE_LG
          })

          if (this.filteredRepoRows.length > 0) {
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.dir_repos_section') })
            }

            ListItemGroup() {
              Repeat<DirectoryRepoRowVm>(this.filteredRepoRows)
                .each((ri: RepeatItem<DirectoryRepoRowVm>): void => {
                  ListItem() {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: 10 }) {
                        Row() {
                          OrbitIcon({
                            icon: $r('app.media.ic_lucide_folder_git_2'),
                            iconSize: 16,
                            iconColor: this.store.palette.accentPrimary
                          })
                        }
                        .width(20)
                        .justifyContent(FlexAlign.Center)

                        Column({ space: 2 }) {
                          Text(ri.item.repo.name)
                            .attributeModifier(
                              orbitTextSubhead(
                                this.store.palette.fgPrimary,
                                ri.item.isCurrent
                                  ? FontWeight.Bold
                                  : FontWeight.Normal
                              )
                            )
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          Text(ri.item.compactRepoPath)
                            .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                        }
                        .alignItems(HorizontalAlign.Start)
                        .layoutWeight(1)

                        if (ri.item.branchLabel.length > 0) {
                          Text(ri.item.branchLabel)
                            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .constraintSize({ maxWidth: 104 })
                        }
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }
                    .width('100%')
                    .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
                    .padding({
                      left: OrbitTokens.SPACE_LG,
                      right: OrbitTokens.SPACE_LG,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .backgroundColor(Color.Transparent)
                    .onClick((): void => {
                      this.store.shellStore.setTextInputFocused(false);
                      dismissHarmonyKeyboard(this.getUIContext());
                      const targetHost = this.targetHostId;
                      this.store.showDirBrowser = false;
                      this.store.startNewSessionDraft(ri.item.repo.path, targetHost);
                    })
                  }
                })
                .key((row: DirectoryRepoRowVm): string => row.repo.path)
                .virtualScroll({ totalCount: this.filteredRepoRows.length })
            }
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .clip(true)
            .divider({
              strokeWidth: OrbitTokens.HAIRLINE,
              color: this.store.palette.hairline,
              startMargin: 48,
              endMargin: OrbitTokens.SPACE_LG
            })
          }
        }
        .width('100%')
        .layoutWeight(1)
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_LG
        })
        .scrollBar(BarState.Auto)
        .cachedCount(8)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )

        // Sticky Bottom Thumb-Zone Action Dock (elevated clean surface, capsule CTAs)
        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(this.store.palette.hairline)

        Column({ space: OrbitTokens.SPACE_SM }) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_folder'),
              iconSize: 13,
              iconColor: this.store.palette.fgMuted
            })
            Text(this.compactCurrentPath)
              .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Row({ space: OrbitTokens.SPACE_SM }) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Row({ space: 6 }) {
                OrbitIcon({
                  icon: this.isCurrentPinned
                    ? $r('app.media.ic_lucide_pin_off')
                    : $r('app.media.ic_lucide_pin'),
                  iconSize: 15,
                  iconColor: this.isCurrentPinned
                    ? this.store.palette.accentPrimary
                    : this.store.palette.iconPrimary
                })
                Text(this.isCurrentPinned ? $r('app.string.dir_pinned') : $r('app.string.dir_pin'))
                  .attributeModifier(
                    orbitTextSubhead(
                      this.isCurrentPinned
                        ? this.store.palette.accentPrimary
                        : this.store.palette.fgPrimary,
                      FontWeight.Medium
                    )
                  )
              }
            }
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({
              left: OrbitTokens.SPACE_LG,
              right: OrbitTokens.SPACE_LG,
              top: OrbitTokens.SPACE_SM,
              bottom: OrbitTokens.SPACE_SM
            })
            .backgroundColor(
              this.isCurrentPinned
                ? this.store.palette.accentPrimarySoft
                : this.store.palette.subtleSurface
            )
            .onClick((): void => {
              const path = this.currentPath;
              const targetHost = this.targetHostId;
              if (this.isCurrentPinned) {
                this.store.unpinWorkspaceByCwd(path, targetHost);
              } else {
                this.store.pinDirectoryAsProject(path, targetHost);
              }
            })

            Button($r('app.string.dir_open_folder', this.currentFolderName), {
              type: ButtonType.Capsule,
              stateEffect: true
            })
              .attributeModifier(
                orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
              )
              .layoutWeight(1)
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_SM,
                bottom: OrbitTokens.SPACE_SM
              })
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .onClick((): void => {
                this.store.shellStore.setTextInputFocused(false);
                dismissHarmonyKeyboard(this.getUIContext());
                const targetHost = this.targetHostId;
                const chosenPath = this.currentPath;
                this.store.showDirBrowser = false;
                this.store.startNewSessionDraft(chosenPath, targetHost);
              })
          }
          .width('100%')
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_MD,
          bottom: this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_SM
            : Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp)
        })
        .backgroundColor(this.store.palette.drawer)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.groupedCanvas)
  }
}
