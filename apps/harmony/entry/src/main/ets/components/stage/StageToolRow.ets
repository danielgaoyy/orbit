import {
  DiffLineDto,
  ToolStepDescriptorDto,
  resolveScopedCwd,
  stripWorkspacePrefix
} from '../../model/OrbitTypes';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitButtonMeta,
  orbitSpanMetaFont,
  orbitSpanMonoFont,
  orbitTextMeta,
  orbitTextMono
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitDisclosureChevron, OrbitIcon } from '../common/OrbitCommonControls';
import { formatElapsedDurationSec } from './StageFoldLogic';

function iconResourceFromRustKind(iconKind: string): Resource | null {
  if (iconKind === 'shell') {
    return $r('app.media.ic_lucide_terminal');
  }
  if (iconKind === 'file_create') {
    return $r('app.media.ic_lucide_file_plus_2');
  }
  if (iconKind === 'file_edit') {
    return $r('app.media.ic_lucide_file_pen_line');
  }
  if (iconKind === 'file_read') {
    return $r('app.media.ic_lucide_file_text');
  }
  if (iconKind === 'web') {
    return $r('app.media.ic_lucide_globe');
  }
  if (iconKind === 'search_files') {
    return $r('app.media.ic_lucide_file_search');
  }
  if (iconKind === 'search_text') {
    return $r('app.media.ic_lucide_search');
  }
  if (iconKind === 'subagent') {
    return $r('app.media.ic_lucide_git_branch');
  }
  if (iconKind === 'timer') {
    return $r('app.media.ic_lucide_timer');
  }
  if (iconKind === 'message') {
    return $r('app.media.ic_lucide_message_square_text');
  }
  if (iconKind === 'plan') {
    return $r('app.media.ic_lucide_list_todo');
  }
  if (iconKind === 'mcp') {
    return $r('app.media.ic_lucide_plug');
  }
  if (iconKind === 'generic') {
    return $r('app.media.ic_lucide_wrench');
  }
  return null;
}

export function resolveToolStepSymbol(desc: ToolStepDescriptorDto | null, toolName: string = ''): Resource {
  if (desc !== null && desc.icon_kind !== undefined && desc.icon_kind.length > 0) {
    const resolved = iconResourceFromRustKind(desc.icon_kind);
    if (resolved !== null) {
      return resolved;
    }
  }
  const lowerTool = toolName.trim().toLowerCase();
  const lowerVerb = desc !== null ? desc.verb.trim().toLowerCase() : '';
  if (desc !== null) {
    if (desc.kind === 'shell') {
      return $r('app.media.ic_lucide_terminal');
    }
    if (desc.kind === 'file_create' || desc.kind === 'create' || desc.kind === 'write') {
      return $r('app.media.ic_lucide_file_plus_2');
    }
    if (desc.kind === 'file_edit' || desc.kind === 'edit') {
      return $r('app.media.ic_lucide_file_pen_line');
    }
    if (desc.kind === 'file_read' || desc.kind === 'read') {
      return $r('app.media.ic_lucide_file_text');
    }
    if (desc.kind === 'search') {
      if (
        lowerTool.includes('web') ||
        lowerTool.includes('fetch') ||
        lowerTool.includes('url') ||
        lowerVerb.includes('web') ||
        lowerVerb.includes('fetch')
      ) {
        return $r('app.media.ic_lucide_globe');
      }
      if (lowerTool.includes('glob') || lowerTool.includes('find_by_name') || lowerVerb.includes('find file')) {
        return $r('app.media.ic_lucide_file_search');
      }
      return $r('app.media.ic_lucide_search');
    }
    if (desc.kind === 'subagent') {
      return $r('app.media.ic_lucide_git_branch');
    }
    if (desc.kind === 'timer') {
      return $r('app.media.ic_lucide_timer');
    }
  }
  if (lowerTool.includes('timer') || lowerTool.includes('schedule')) {
    return $r('app.media.ic_lucide_timer');
  }
  if (
    lowerTool.includes('send_message') ||
    lowerTool.includes('message_peer') ||
    lowerTool.includes('send_agent_prompt')
  ) {
    return $r('app.media.ic_lucide_message_square_text');
  }
  if (
    lowerTool.includes('todo') ||
    lowerTool.includes('plan') ||
    lowerTool.includes('update_steps') ||
    lowerVerb.includes('plan') ||
    lowerVerb.includes('todo')
  ) {
    return $r('app.media.ic_lucide_list_todo');
  }
  if (lowerTool.startsWith('mcp_') || lowerTool.includes('mcp')) {
    return $r('app.media.ic_lucide_plug');
  }
  if (lowerTool.includes('web') || lowerTool.includes('fetch')) {
    return $r('app.media.ic_lucide_globe');
  }
  return $r('app.media.ic_lucide_wrench');
}

interface MiniDiffPreviewRow {
  key: string;
  isFileHeader: boolean;
  filePath: string;
  line: DiffLineDto | null;
}

@ComponentV2
export struct StageToolRow {
  @Param @Require item: OrbitTimelineItemModel;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param allowInterrupt: boolean = true;
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';

  @Local private userToggled: boolean = false;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private get effectiveHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId;
  }

  private get effectiveAgentId(): string {
    return this.agentId.trim().length > 0 ? this.agentId.trim() : this.store.selectedAgentId;
  }

  private get effectiveCwd(): string {
    return resolveScopedCwd(this.effectiveHostId, this.cwd, this.store.selectedHostId, this.store.activeCwd);
  }

  @Monitor('item')
  onItemChanged(_mon: IMonitor): void {
    this.userToggled = false;
  }

  @Computed
  get hasExpandableDetail(): boolean {
    const desc = this.item.stepDescriptor;
    const det = this.item.detail;
    if (desc !== null) {
      if (desc.has_expandable_detail) {
        return true;
      }
      if (desc.kind === 'read' || desc.kind === 'file_read') {
        return false;
      }
      return det !== null && (det.output_preview ?? '').trim().length > 0;
    }
    return this.fullStepSnippet.trim().length > 0;
  }

  @Computed
  get effectiveExpanded(): boolean {
    if (!this.hasExpandableDetail) {
      return false;
    }
    if (this.userToggled) {
      return this.item.detailExpanded;
    }
    return this.item.detailExpanded || this.item.isTrailingFailure;
  }

  private handleRowTap(): void {
    const desc = this.item.stepDescriptor;
    if (!this.hasExpandableDetail) {
      if (desc !== null) {
        if (
          (desc.kind === 'read' || desc.kind === 'file_read') &&
          desc.open_path !== null &&
          desc.open_path.length > 0
        ) {
          if (this.hostId.trim().length > 0 || this.cwd.trim().length > 0) {
            this.store.openFileExplorerScoped(this.effectiveHostId, this.effectiveCwd, desc.open_path);
          } else {
            this.store.openFileExplorer(desc.open_path);
          }
          this.store.triggerHapticPreset('selection');
          return;
        }
        if (
          (desc.kind === 'edit' || desc.kind === 'create' || desc.kind === 'file_edit') &&
          this.firstDiffFilePath.length > 0
        ) {
          this.store.openGitInspector(
            this.firstDiffFilePath,
            this.cwd.trim().length > 0 ? this.cwd : undefined,
            this.hostId.trim().length > 0 ? this.hostId.trim() : undefined
          );
          this.store.triggerHapticPreset('selection');
          return;
        }
        if (desc.kind === 'subagent') {
          const targetCrewHost = this.crewHostId.trim().length > 0 ? this.crewHostId.trim() : this.effectiveHostId;
          const targetCrewAgent = this.crewAgentId.trim().length > 0 ? this.crewAgentId.trim() : this.effectiveAgentId;
          this.store.openSubagentCrewPanel(targetCrewHost, targetCrewAgent);
          this.store.triggerHapticPreset('selection');
          return;
        }
      }
      return;
    }
    this.toggleExpanded();
  }

  private toggleExpanded(): void {
    const nextState = !this.effectiveExpanded;
    OrbitTheme.animateDisclosure(this.getUIContext(), this.store.reducedMotion, () => {
      this.userToggled = true;
      this.item.detailExpanded = nextState;
    });
    this.store.triggerHapticPreset('selection');
  }

  @Computed
  get miniDiffPreviewRows(): MiniDiffPreviewRow[] {
    const files = this.item.diffFiles;
    const rows: MiniDiffPreviewRow[] = [];
    const multiFile = files.length > 1;
    let diffLineCount = 0;
    for (let fIdx = 0; fIdx < files.length && diffLineCount < 16; fIdx++) {
      const df = files[fIdx];
      if (multiFile) {
        rows.push({
          key: `fh_${df.path}_${fIdx}`,
          isFileHeader: true,
          filePath: df.path,
          line: null
        });
      }
      for (let lIdx = 0; lIdx < df.lines.length && diffLineCount < 16; lIdx++) {
        rows.push({
          key: `dl_${df.path}_${lIdx}`,
          isFileHeader: false,
          filePath: df.path,
          line: df.lines[lIdx]
        });
        diffLineCount++;
      }
    }
    return rows;
  }

  @Computed
  get firstDiffFilePath(): string {
    if (this.item.diffFiles.length > 0) {
      return this.item.diffFiles[0].path;
    }
    if (this.item.detail !== null && (this.item.detail.path ?? '').length > 0) {
      return this.item.detail.path ?? '';
    }
    return '';
  }

  @Computed
  get fullStepSnippet(): string {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    const det = this.item.detail;
    const parts: string[] = [];
    if (det !== null) {
      if ((det.command ?? '').trim().length > 0) {
        parts.push(`$ ${(det.command ?? '').trim()}`);
      }
      if (det.cwd !== undefined && det.cwd !== null && det.cwd.trim().length > 0) {
        parts.push(`cwd: ${det.cwd.trim()}`);
      }
      if ((det.path ?? '').trim().length > 0) {
        let pathLine = (det.path ?? '').trim();
        if (det.start_line !== undefined && det.start_line !== null) {
          pathLine = det.end_line !== undefined && det.end_line !== null
            ? `${pathLine}:${det.start_line}-${det.end_line}`
            : `${pathLine}:${det.start_line}`;
        }
        parts.push(pathLine);
      }
      if ((det.query ?? '').trim().length > 0) {
        parts.push(`query: ${(det.query ?? '').trim()}`);
      }
      if (det.scope !== undefined && det.scope !== null && det.scope.trim().length > 0) {
        parts.push(`scope: ${det.scope.trim()}`);
      }
      if ((det.role ?? '').trim().length > 0) {
        parts.push(`subagent: ${(det.role ?? '').trim()}`);
      }
      if ((det.tool_name ?? '').trim().length > 0 && parts.length === 0) {
        parts.push(`tool: ${(det.tool_name ?? '').trim()}`);
      }
      if ((det.prompt_preview ?? '').trim().length > 0) {
        parts.push((det.prompt_preview ?? '').trim());
      }
      if (
        det.output_preview !== undefined &&
        det.output_preview !== null &&
        det.output_preview.trim().length > 0
      ) {
        parts.push(det.output_preview.trim());
      } else if (
        det.unified_diff !== undefined &&
        det.unified_diff !== null &&
        det.unified_diff.trim().length > 0
      ) {
        parts.push(det.unified_diff.trim());
      } else if ((det.arguments_json ?? '').trim().length > 0) {
        parts.push((det.arguments_json ?? '').trim());
      }
      if (det.exit_code !== undefined && det.exit_code !== null && det.exit_code !== 0) {
        parts.push(`exit code: ${det.exit_code}`);
      }
    }
    if (parts.length === 0) {
      if (desc !== null) {
        const header = desc.target.length > 0 ? `${desc.verb} ${desc.target}` : desc.verb;
        if (desc.secondary_meta !== null && desc.secondary_meta.length > 0) {
          return `${header}\n${desc.secondary_meta}`;
        }
        return header;
      }
      return (this.item.title.length > 0 ? this.item.title : (this.item.rawText || 'Tool call completed')).trim();
    }
    return parts.join('\n');
  }

  @Computed
  get liveStepElapsedLabel(): string {
    const desc = this.item.stepDescriptor;
    const isRunning = desc !== null ? desc.is_running : this.item.status === 'running';
    if (!isRunning || this.item.startedAtMs <= 0) {
      return '';
    }
    const elapsedSec = Math.max(0, this.store.liveClockSec - Math.floor(this.item.startedAtMs / 1000));
    return elapsedSec > 0 ? formatElapsedDurationSec(elapsedSec) : '';
  }

  @Builder
  private renderDescriptorRow() {
    if (this.item.stepDescriptor !== null) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (
          this.item.isTrailingFailure ||
          this.item.stepDescriptor.is_failed ||
          this.item.stepDescriptor.is_denied
        ) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_triangle_alert'),
            iconSize: 13,
            iconColor: ORBIT_COLOR.statusDanger
          })
        } else {
          OrbitIcon({
            icon: resolveToolStepSymbol(this.item.stepDescriptor, this.item.title),
            iconSize: 13,
            iconColor: this.item.stepDescriptor.is_running
              ? ORBIT_COLOR.fgSecondary
              : ORBIT_COLOR.fgMuted
          })
        }

        Text() {
          Span(this.item.stepDescriptor.verb)
            .font(orbitSpanMetaFont(FontWeight.Medium))
            .fontColor(
              this.item.stepDescriptor.is_failed || this.item.stepDescriptor.is_denied
                ? ORBIT_COLOR.statusDanger
                : ORBIT_COLOR.fgSecondary
            )
          if (this.item.stepDescriptor.target.length > 0) {
            Span(`  ${this.item.stepDescriptor.target}`)
              .font(orbitSpanMonoFont(FontWeight.Medium))
              .fontColor(
                this.item.stepDescriptor.is_failed || this.item.stepDescriptor.is_denied
                  ? ORBIT_COLOR.statusDanger
                  : ORBIT_COLOR.fgPrimary
              )
          }
          if (
            this.item.stepDescriptor.secondary_meta !== null &&
            this.item.stepDescriptor.secondary_meta.length > 0
          ) {
            Span(`  ${this.item.stepDescriptor.secondary_meta}`)
              .font(orbitSpanMetaFont())
              .fontColor(ORBIT_COLOR.fgMuted)
          }
        }
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

        if (this.liveStepElapsedLabel.length > 0) {
          Text(this.liveStepElapsedLabel)
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
        } else if (
          this.item.stepDescriptor.additions > 0 ||
          this.item.stepDescriptor.deletions > 0
        ) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            if (this.item.stepDescriptor.additions > 0) {
              Text(`+${this.item.stepDescriptor.additions}`)
                .attributeModifier(
                  orbitTextMeta(ORBIT_COLOR.statusDirect, FontWeight.Medium)
                )
            }
            if (this.item.stepDescriptor.deletions > 0) {
              Text(`-${this.item.stepDescriptor.deletions}`)
                .attributeModifier(
                  orbitTextMeta(ORBIT_COLOR.statusDanger, FontWeight.Medium)
                )
            }
          }
        } else if (
          this.item.stepDescriptor.exit_code !== null &&
          this.item.stepDescriptor.exit_code !== 0
        ) {
          Text(`exit ${this.item.stepDescriptor.exit_code}`)
            .attributeModifier(orbitTextMono(ORBIT_COLOR.statusDanger, FontWeight.Medium))
        }

        if (this.hasExpandableDetail) {
          OrbitDisclosureChevron({
            expanded: this.effectiveExpanded,
            iconSize: 12,
            slotSize: 16,
            iconColor: ORBIT_COLOR.fgMuted
          })
        } else if (
          (this.item.stepDescriptor.kind === 'read' ||
            this.item.stepDescriptor.kind === 'file_read') &&
          this.item.stepDescriptor.open_path !== null &&
          this.item.stepDescriptor.open_path.length > 0
        ) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_file_symlink'),
            iconSize: 12,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
      .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.handleRowTap();
      })
    } else {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied') {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_triangle_alert'),
            iconSize: 13,
            iconColor: ORBIT_COLOR.statusDanger
          })
        } else {
          OrbitIcon({
            icon: resolveToolStepSymbol(null, this.item.title),
            iconSize: 13,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
        Text(this.item.title.length > 0 ? this.item.title : 'Tool step')
          .attributeModifier(
            orbitTextMono(
              this.item.status === 'failed' || this.item.status === 'denied'
                ? ORBIT_COLOR.statusDanger
                : ORBIT_COLOR.fgSecondary
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (this.liveStepElapsedLabel.length > 0) {
          Text(this.liveStepElapsedLabel)
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
        }
        if (this.hasExpandableDetail) {
          OrbitDisclosureChevron({
            expanded: this.effectiveExpanded,
            iconSize: 12,
            slotSize: 16,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
      .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.handleRowTap();
      })
    }
  }

  @Builder
  private renderExpandedToolDetail() {
    if (this.item.diffFiles.length > 0) {
      // Scrollbar flush-edge invariant: keep outer bordered box unpadded and place padding
      // inside `Scroll()` content so scrollbars always render flush against the box edge.
      Column({ space: 0 }) {
        Scroll() {
          Column({ space: 2 }) {
            ForEach(
              this.miniDiffPreviewRows,
              (row: MiniDiffPreviewRow) => {
                if (row.isFileHeader) {
                  Text(stripWorkspacePrefix(row.filePath, this.effectiveCwd))
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                    .padding({
                      left: OrbitTokens.SPACE_SM,
                      right: OrbitTokens.SPACE_SM,
                      top: OrbitTokens.SPACE_XS,
                      bottom: 2
                    })
                    .maxLines(1)
                } else if (row.line !== null) {
                  Text(
                    row.line.kind === 'hunk_header' || row.line.kind === 'meta'
                      ? row.line.content
                      : `${row.line.kind === 'added' ? '+' : row.line.kind === 'removed' ? '-' : ' '} ${row.line.content}`
                  )
                    .attributeModifier(
                      orbitTextMono(
                        row.line.kind === 'added'
                          ? ORBIT_COLOR.statusDirect
                          : row.line.kind === 'removed'
                            ? ORBIT_COLOR.statusDanger
                            : row.line.kind === 'hunk_header' || row.line.kind === 'meta'
                              ? ORBIT_COLOR.fgMuted
                              : ORBIT_COLOR.fgSecondary
                      )
                    )
                    .constraintSize({ minWidth: '100%' })
                    .copyOption(CopyOptions.LocalDevice)
                    .backgroundColor(
                      row.line.kind === 'added'
                        ? ORBIT_COLOR.diffAddedBg
                        : row.line.kind === 'removed'
                          ? ORBIT_COLOR.diffRemovedBg
                          : Color.Transparent
                    )
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                    .maxLines(1)
                }
              },
              (row: MiniDiffPreviewRow): string => row.key
            )
          }
          .padding({ top: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
          .constraintSize({ minWidth: '100%' })
          .alignItems(HorizontalAlign.Start)
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .width('100%')

        Row({ space: OrbitTokens.SPACE_SM }) {
          if (
            this.item.stepDescriptor !== null &&
            this.item.stepDescriptor.open_path !== null &&
            this.item.stepDescriptor.open_path.length > 0
          ) {
            Button($r('app.string.action_open'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
              )
              .height(OrbitTokens.CONTROL_PILL_SM)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              .onClick(() => {
                const openPath = this.item.stepDescriptor?.open_path ?? null;
                if (openPath !== null) {
                  if (this.hostId.trim().length > 0 || this.cwd.trim().length > 0) {
                    this.store.openFileExplorerScoped(this.effectiveHostId, this.effectiveCwd, openPath);
                  } else {
                    this.store.openFileExplorer(openPath);
                  }
                }
              })
          }
          OrbitCopyIconButton({
            content: this.fullStepSnippet,
            toastLabel: 'Copied diff snippet',
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.CONTROL_PILL_SM,
            iconSize: 13
          })
          Button($r('app.string.sidebar_fullDiff'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
            )
            .height(OrbitTokens.CONTROL_PILL_SM)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .onClick(() => {
              this.store.openGitInspector(
                this.firstDiffFilePath,
                this.cwd.trim().length > 0 ? this.cwd : undefined,
                this.hostId.trim().length > 0 ? this.hostId.trim() : undefined
              );
            })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_SM,
          right: OrbitTokens.SPACE_SM,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_SM
        })
        .border({
          width: { top: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })
        .justifyContent(FlexAlign.End)
      }
      .width('100%')
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({
        width: OrbitTokens.HAIRLINE,
        color: this.item.isTrailingFailure ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.hairline
      })
      .clip(true)
    } else {
      Column({ space: 0 }) {
        if (
          this.item.stepDescriptor !== null &&
          this.item.stepDescriptor.open_path !== null &&
          this.item.stepDescriptor.open_path.length > 0
        ) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            Button($r('app.string.action_open'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
              )
              .height(OrbitTokens.CONTROL_PILL_SM)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              .onClick(() => {
                const openPath = this.item.stepDescriptor?.open_path ?? null;
                if (openPath !== null) {
                  if (this.hostId.trim().length > 0 || this.cwd.trim().length > 0) {
                    this.store.openFileExplorerScoped(this.effectiveHostId, this.effectiveCwd, openPath);
                  } else {
                    this.store.openFileExplorer(openPath);
                  }
                }
              })
            Blank()
            OrbitCopyIconButton({
              content: this.fullStepSnippet,
              toastLabel: 'Copied step detail',
              accessibilityLabel: $r('app.string.action_copy'),
              buttonSize: OrbitTokens.CONTROL_PILL_SM,
              iconSize: 13
            })
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .border({
            width: { bottom: OrbitTokens.HAIRLINE },
            color: ORBIT_COLOR.hairline
          })
          .alignItems(VerticalAlign.Center)

          Scroll() {
            Text(this.fullStepSnippet)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
              .lineHeight(OrbitTokens.LINE_HEIGHT_META)
              .wordBreak(WordBreak.BREAK_WORD)
              .width('100%')
              .padding(OrbitTokens.SPACE_SM)
              .copyOption(CopyOptions.LocalDevice)
          }
          .scrollable(ScrollDirection.Vertical)
          .scrollBar(BarState.Auto)
          .constraintSize({ maxHeight: 220 })
          .nestedScroll({
            scrollForward: NestedScrollMode.SELF_FIRST,
            scrollBackward: NestedScrollMode.SELF_FIRST
          })
          .width('100%')
        } else {
          Stack({ alignContent: Alignment.TopEnd }) {
            Scroll() {
              Text(this.fullStepSnippet)
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .wordBreak(WordBreak.BREAK_WORD)
                .width('100%')
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.CONTROL_PILL_SM + OrbitTokens.SPACE_MD
                })
                .copyOption(CopyOptions.LocalDevice)
            }
            .scrollable(ScrollDirection.Vertical)
            .scrollBar(BarState.Auto)
            .constraintSize({ maxHeight: 220 })
            .nestedScroll({
              scrollForward: NestedScrollMode.SELF_FIRST,
              scrollBackward: NestedScrollMode.SELF_FIRST
            })
            .width('100%')

            OrbitCopyIconButton({
              content: this.fullStepSnippet,
              toastLabel: 'Copied step detail',
              accessibilityLabel: $r('app.string.action_copy'),
              buttonSize: OrbitTokens.CONTROL_PILL_SM,
              iconSize: 13
            })
              .margin({ top: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_SM })
          }
          .width('100%')
        }
      }
      .width('100%')
      .backgroundColor(
        this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied'
          ? ORBIT_COLOR.statusDangerSoft
          : ORBIT_COLOR.code
      )
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({
        width: OrbitTokens.HAIRLINE,
        color:
          this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied'
            ? ORBIT_COLOR.statusDanger
            : ORBIT_COLOR.hairline
      })
      .clip(true)
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_XS }) {
      this.renderDescriptorRow()

      if (this.effectiveExpanded) {
        Column() {
          this.renderExpandedToolDetail()
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
      }

      if (this.item.showStallBanner) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_triangle_alert'),
            iconSize: 13,
            iconColor: ORBIT_COLOR.statusWarning
          })
          Text($r('app.string.stage_stalled_hint'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.allowInterrupt) {
            Button($r('app.string.stage_interrupt_and_continue'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.listCard)
              )
              .height(OrbitTokens.CONTROL_PILL_SM)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.borderDefault })
              .onClick(() => {
                this.store.interruptAndContinueCurrentAgent(
                  this.hostId.trim().length > 0 ? this.hostId.trim() : undefined,
                  this.agentId.trim().length > 0 ? this.agentId.trim() : undefined
                );
              })
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .backgroundColor(ORBIT_COLOR.statusWarningSoft)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .alignItems(VerticalAlign.Center)
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .clip(true)
  }
}
