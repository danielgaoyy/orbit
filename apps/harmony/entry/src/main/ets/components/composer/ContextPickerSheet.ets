import {
  SlashCommandDto,
  isHostConnectionOnline,
  slashCommandSymbol
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitInputModifier,
  OrbitSearchIconModifier,
  OrbitTokens,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInteractiveRowBg,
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

import { resolveLocalizedSlashCommandDesc } from './ComposerDispatchLogic';

const CONTEXT_FILE_FILTER_DEBOUNCE_MS: number = 80;
const CONTEXT_FILES_LOADING_GRACE_MS: number = 4000;

interface ContextSlashCommandRow {
  cmd: SlashCommandDto;
  cleanDescription: ResourceStr;
}

@ComponentV2
export struct ContextPickerSheet {
  @Local fileQuery: string = '';
  @Local debouncedFileQuery: string = '';
  @Local worktreeDraft: string = '';
  @Local private isLoadingWorkspaceFiles: boolean = false;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  private readonly worktreeInputMod: OrbitInputModifier = orbitInputMono(
    ORBIT_COLOR.fgPrimary,
    ORBIT_COLOR.fgMuted,
    ORBIT_COLOR.listCard
  );
  private readonly searchIconsMod: OrbitSearchIconModifier = orbitSearchIcons(ORBIT_COLOR);
  private fileFilterTimerId: number = -1;
  private fileLoadGraceTimerId: number = -1;

  aboutToAppear(): void {
    this.worktreeDraft = this.store.worktreeBranch;
    this.beginWorkspaceFilesLoadingGraceIfNeeded();
  }

  aboutToDisappear(): void {
    this.clearFileFilterTimer();
    this.clearFileLoadGraceTimer();
  }

  @Monitor('store.workspaceFiles')
  onWorkspaceFilesUpdated(_mon: IMonitor): void {
    if (this.store.workspaceFiles.length > 0 && this.isLoadingWorkspaceFiles) {
      this.clearFileLoadGraceTimer();
      this.isLoadingWorkspaceFiles = false;
    }
  }

  @Monitor('fleetStore.selectedHostId', 'store.selectedAgentId', 'store.activeCwd')
  onContextScopeChanged(_mon: IMonitor): void {
    this.worktreeDraft = this.store.worktreeBranch;
    this.beginWorkspaceFilesLoadingGraceIfNeeded();
  }

  private clearFileLoadGraceTimer(): void {
    if (this.fileLoadGraceTimerId !== -1) {
      clearTimeout(this.fileLoadGraceTimerId);
      this.fileLoadGraceTimerId = -1;
    }
  }

  private beginWorkspaceFilesLoadingGraceIfNeeded(): void {
    this.clearFileLoadGraceTimer();
    const host = resolveSelectedHost(this.store);
    const hostOnline = host !== null && isHostConnectionOnline(host.connection_state);
    if (
      this.store.workspaceFiles.length === 0 &&
      !this.store.isNetworkOffline &&
      hostOnline &&
      this.store.selectedHostId.length > 0 &&
      this.store.activeCwd.length > 0
    ) {
      this.isLoadingWorkspaceFiles = true;
      this.fileLoadGraceTimerId = setTimeout((): void => {
        this.fileLoadGraceTimerId = -1;
        this.isLoadingWorkspaceFiles = false;
      }, CONTEXT_FILES_LOADING_GRACE_MS);
    } else {
      this.isLoadingWorkspaceFiles = false;
    }
  }

  private clearFileFilterTimer(): void {
    if (this.fileFilterTimerId !== -1) {
      clearTimeout(this.fileFilterTimerId);
      this.fileFilterTimerId = -1;
    }
  }

  private scheduleFileFilter(nextQuery: string): void {
    this.fileQuery = nextQuery;
    this.clearFileFilterTimer();
    const trimmed = nextQuery.trim();
    if (trimmed.length === 0) {
      this.debouncedFileQuery = '';
      return;
    }
    this.fileFilterTimerId = setTimeout((): void => {
      this.fileFilterTimerId = -1;
      this.debouncedFileQuery = nextQuery;
    }, CONTEXT_FILE_FILTER_DEBOUNCE_MS);
  }

  @Computed
  get slashCommandRows(): ContextSlashCommandRow[] {
    const cmds = this.store.filterSlashCommands('');
    const out: ContextSlashCommandRow[] = [];
    for (let i = 0; i < cmds.length; i++) {
      const cmd = cmds[i];
      out.push({
        cmd: cmd,
        cleanDescription: resolveLocalizedSlashCommandDesc(cmd.id, cmd.description)
      });
    }
    return out;
  }

  @Computed
  get filteredFiles(): string[] {
    const q = this.debouncedFileQuery.trim().toLowerCase();
    const files = this.store.workspaceFiles;
    const out: string[] = [];
    for (let i = 0; i < files.length; i++) {
      const f = files[i];
      if (q.length === 0 || f.toLowerCase().indexOf(q) >= 0) {
        out.push(f);
        if (out.length >= 200) {
          break;
        }
      }
    }
    return out;
  }

  @Builder
  private renderLiveContextRow(
    badge: string,
    badgeColor: ResourceColor,
    label: ResourceStr,
    onTap: () => void
  ) {
    ListItem() {
      Button({ type: ButtonType.Normal, stateEffect: true }) {
        Row({ space: OrbitTokens.SPACE_MD }) {
          Text(badge)
            .attributeModifier(orbitTextMono(badgeColor, FontWeight.Bold))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .constraintSize({ minWidth: 80 })
            .flexShrink(0)
          Text(label)
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          SymbolGlyph($r('sys.symbol.plus'))
            .fontSize(16)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.accentPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        dismissHarmonyKeyboard(this.getUIContext());
        onTap();
      })
    }
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.context_picker_title'),
        onClose: (): void => {
          this.store.showContextPickerSheet = false;
        }
      })

      List() {
        // 1. Live Context
        ListItem() {
          OrbitSectionHeader({ title: $r('app.string.context_picker_section_live'), isFirst: true })
        }

        ListItemGroup() {
          this.renderLiveContextRow(
            '@diff',
            ORBIT_COLOR.statusDirect,
            $r('app.string.context_picker_working_diff'),
            (): void => {
              this.store.attachWorkingTreeDiffBadge();
              this.store.showContextPickerSheet = false;
            }
          )
          this.renderLiveContextRow(
            '@staged',
            ORBIT_COLOR.accentPrimary,
            $r('app.string.context_picker_staged_diff'),
            (): void => {
              this.store.attachStagedDiffBadge();
              this.store.showContextPickerSheet = false;
            }
          )
          this.renderLiveContextRow(
            '@terminal',
            ORBIT_COLOR.statusRelay,
            $r('app.string.context_picker_terminal_output'),
            (): void => {
              this.store.attachTerminalOutputBadge();
              this.store.showContextPickerSheet = false;
            }
          )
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

        if (this.store.selectedAgentId.length === 0) {
          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.context_picker_section_worktree') })
          }

          ListItem() {
            Row({ space: OrbitTokens.SPACE_SM }) {
              TextInput({
                placeholder: $r('app.string.context_picker_worktree_placeholder'),
                text: this.worktreeDraft
              })
                .attributeModifier(this.worktreeInputMod)
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .layoutWeight(1)
                .onChange((v: string): void => {
                  this.worktreeDraft = v;
                })

              Button($r('app.string.context_picker_set_branch'))
                .attributeModifier(
                  orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .onClick((): void => {
                  dismissHarmonyKeyboard(this.getUIContext());
                  this.store.triggerHapticPreset('selection');
                  this.store.worktreeBranch = this.worktreeDraft.trim();
                  this.store.showContextPickerSheet = false;
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
        }

        // 2. Slash Commands
        ListItem() {
          OrbitSectionHeader({ title: $r('app.string.context_picker_section_commands') })
        }

        ListItemGroup() {
          Repeat<ContextSlashCommandRow>(this.slashCommandRows)
            .each((ri: RepeatItem<ContextSlashCommandRow>) => {
              ListItem() {
                Button({ type: ButtonType.Normal, stateEffect: true }) {
                  Row({ space: OrbitTokens.SPACE_MD }) {
                    OrbitIcon({
                      icon: slashCommandSymbol(ri.item.cmd.id),
                      iconSize: 16,
                      iconColor: ORBIT_COLOR.accentPrimary
                    })
                    Column({ space: 2 }) {
                      Text(ri.item.cmd.command)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(ri.item.cleanDescription)
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                .hoverEffect(HoverEffect.Highlight)
                .onClick((): void => {
                  dismissHarmonyKeyboard(this.getUIContext());
                  this.store.executeSlashCommand(ri.item.cmd);
                  this.store.showContextPickerSheet = false;
                })
              }
            })
            .key((row: ContextSlashCommandRow): string => row.cmd.id)
            .virtualScroll({ totalCount: this.slashCommandRows.length })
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

        // 3. Workspace Files (@file)
        ListItem() {
          OrbitSectionHeader({ title: $r('app.string.context_picker_section_files') })
        }

        ListItem() {
          Search({ value: this.fileQuery, placeholder: $r('app.string.files_search_placeholder') })
            .attributeModifier(this.searchIconsMod)
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .backgroundColor(ORBIT_COLOR.listCard)
            .placeholderColor(ORBIT_COLOR.fgMuted)
            .fontColor(ORBIT_COLOR.fgPrimary)
            .textFont({ size: OrbitTokens.FONT_SUBHEAD_RES })
            .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD_RES })
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .margin({ bottom: OrbitTokens.SPACE_SM })
            .onChange((val: string): void => {
              this.scheduleFileFilter(val);
            })
        }

        if (this.filteredFiles.length === 0) {
          ListItem() {
            if (
              this.debouncedFileQuery.trim().length > 0 ||
              (this.fileQuery.trim().length > 0 && this.store.workspaceFiles.length > 0)
            ) {
              Text($r('app.string.composer_no_matches_query'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .padding({
                  left: OrbitTokens.SPACE_XS,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
            } else if (this.isLoadingWorkspaceFiles) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitSpinner({
                  spinnerSize: 13,
                  tone: 'muted'
                })
                Text($r('app.string.composer_loading_files'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .maxLines(1)
              }
              .alignItems(VerticalAlign.Center)
              .padding({
                left: OrbitTokens.SPACE_XS,
                top: OrbitTokens.SPACE_SM,
                bottom: OrbitTokens.SPACE_SM
              })
            } else {
              Text($r('app.string.context_picker_files_empty'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .padding({
                  left: OrbitTokens.SPACE_XS,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
            }
          }
        } else {
          ListItemGroup() {
            Repeat<string>(this.filteredFiles)
              .each((ri: RepeatItem<string>) => {
                ListItem() {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Text(`@${ri.item}`)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.CENTER)
                        .layoutWeight(1)
                      Text($r('app.string.context_picker_attach_action'))
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .flexShrink(0)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick((): void => {
                    dismissHarmonyKeyboard(this.getUIContext());
                    this.store.attachFileBadge(ri.item);
                    this.store.showContextPickerSheet = false;
                  })
                }
              })
              .key((filePath: string): string => filePath)
              .virtualScroll({ totalCount: this.filteredFiles.length })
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
      .layoutWeight(1)
      .cachedCount(8)
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_XS,
        bottom: 0
      })
      .contentEndOffset(
        this.store.keyboardHeightVp > 0
          ? this.store.keyboardHeightVp + OrbitTokens.SPACE_MD
          : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
      )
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
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
  }
}
