import {
  DiffLineDto,
  ToolStepDescriptorDto,
  stripWorkspacePrefix
} from '../../model/OrbitTypes';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitTokens,
  orbitButtonMeta,
  orbitSpanMetaFont,
  orbitSpanMonoFont,
  orbitSpanSubheadFont,
  orbitTextMeta,
  orbitTextMono
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitDisclosureChevron } from '../common/OrbitCommonControls';
import { formatElapsedDurationSec } from './StageFoldLogic';

function stepDescriptorSymbol(desc: ToolStepDescriptorDto): Resource {
  if (desc.kind === 'shell') {
    return $r('sys.symbol.code');
  }
  if (desc.kind === 'edit' || desc.kind === 'create' || desc.kind === 'file_edit') {
    return $r('sys.symbol.square_and_pencil');
  }
  if (desc.kind === 'read' || desc.kind === 'file_read') {
    return $r('sys.symbol.doc_text');
  }
  if (desc.kind === 'search') {
    return $r('sys.symbol.magnifyingglass');
  }
  if (desc.kind === 'subagent') {
    return $r('sys.symbol.person_2');
  }
  return $r('sys.symbol.wrench_and_screwdriver');
}

interface MiniDiffPreviewRow {
  key: string;
  isFileHeader: boolean;
  filePath: string;
  line: DiffLineDto | null;
}

@ComponentV2
export struct StageToolRow {
  @Param item: OrbitTimelineItemModel = new OrbitTimelineItemModel({ item_type: 'tool_call', seq: 0 });

  @Local private userToggled: boolean = false;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  @Computed
  get hasExpandableDetail(): boolean {
    const desc = this.item.stepDescriptor;
    const det = this.item.detail;
    if (desc !== null) {
      if (desc.kind === 'read' || desc.kind === 'file_read') {
        return false;
      }
      if (desc.kind === 'search') {
        return det !== null && (det.output_preview ?? '').trim().length > 0;
      }
      if (desc.kind === 'edit' || desc.kind === 'create' || desc.kind === 'file_edit') {
        return this.item.diffFiles.length > 0 ||
          (det !== null && (det.unified_diff ?? '').trim().length > 0);
      }
      if (desc.kind === 'shell') {
        return det !== null && (
          (det.command ?? '').trim().length > 0 ||
          (det.output_preview ?? '').trim().length > 0
        );
      }
      if (desc.kind === 'subagent') {
        return det !== null && (
          (det.prompt_preview ?? '').trim().length > 0 ||
          (det.output_preview ?? '').trim().length > 0
        );
      }
      const args = (det?.arguments_json ?? '').trim();
      const hasArgs = args.length > 0 && args !== '{}' && args !== 'null';
      return this.item.diffFiles.length > 0 ||
        hasArgs ||
        (det !== null && (det.output_preview ?? '').trim().length > 0);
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
          this.store.openFileExplorer(desc.open_path);
          this.store.triggerHapticPreset('selection');
          return;
        }
        if (
          (desc.kind === 'edit' || desc.kind === 'create' || desc.kind === 'file_edit') &&
          this.firstDiffFilePath.length > 0
        ) {
          this.store.openGitInspector(this.firstDiffFilePath);
          this.store.triggerHapticPreset('selection');
          return;
        }
        if (desc.kind === 'subagent') {
          this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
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
    this.userToggled = true;
    const duration = this.store.reducedMotion ? 0 : 180;
    if (duration > 0) {
      this.getUIContext().animateTo({ duration: duration, curve: Curve.EaseInOut }, () => {
        this.item.detailExpanded = nextState;
      });
    } else {
      this.item.detailExpanded = nextState;
    }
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
  private renderDescriptorRow(desc: ToolStepDescriptorDto | null) {
    if (desc !== null) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (desc.is_running) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(this.store.palette.accentPrimary)
        } else if (this.item.isTrailingFailure || desc.is_failed || desc.is_denied) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle_fill'))
            .fontSize(13)
            .fontColor([this.store.palette.statusDanger])
        } else {
          SymbolGlyph(stepDescriptorSymbol(desc))
            .fontSize(13)
            .fontColor([this.store.palette.fgMuted])
        }

        Text() {
          Span(desc.verb)
            .font(orbitSpanSubheadFont(FontWeight.Normal))
            .fontColor(
              desc.is_failed || desc.is_denied
                ? this.store.palette.statusDanger
                : this.store.palette.fgSecondary
            )
          if (desc.target.length > 0) {
            Span(`  ${stripWorkspacePrefix(desc.target, this.store.activeCwd)}`)
              .font(orbitSpanMonoFont(FontWeight.Medium))
              .fontColor(
                desc.is_failed || desc.is_denied
                  ? this.store.palette.statusDanger
                  : this.store.palette.fgPrimary
              )
          }
          if (desc.secondary_meta !== null && desc.secondary_meta.length > 0) {
            Span(`  ${desc.secondary_meta}`)
              .font(orbitSpanMetaFont())
              .fontColor(this.store.palette.fgMuted)
          }
        }
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

        if (this.liveStepElapsedLabel.length > 0) {
          Text(this.liveStepElapsedLabel)
            .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
        } else if (desc.additions > 0 || desc.deletions > 0) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            if (desc.additions > 0) {
              Text(`+${desc.additions}`)
                .attributeModifier(
                  orbitTextMeta(this.store.palette.statusDirect, FontWeight.Medium)
                )
            }
            if (desc.deletions > 0) {
              Text(`-${desc.deletions}`)
                .attributeModifier(
                  orbitTextMeta(this.store.palette.statusDanger, FontWeight.Medium)
                )
            }
          }
        } else if (desc.exit_code !== null && desc.exit_code !== 0) {
          Text(`exit ${desc.exit_code}`)
            .attributeModifier(orbitTextMono(this.store.palette.statusDanger, FontWeight.Medium))
        }

        if (this.hasExpandableDetail) {
          OrbitDisclosureChevron({
            expanded: this.effectiveExpanded,
            iconSize: 12,
            slotSize: 16,
            iconColor: this.store.palette.fgMuted
          })
        } else if (
          (desc.kind === 'read' || desc.kind === 'file_read') &&
          desc.open_path !== null &&
          desc.open_path.length > 0
        ) {
          SymbolGlyph($r('sys.symbol.arrow_up_right'))
            .fontSize(12)
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .fontColor([this.store.palette.fgMuted])
        }
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
      .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.handleRowTap();
      })
    } else {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied') {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle_fill'))
            .fontSize(13)
            .fontColor([this.store.palette.statusDanger])
        } else {
          SymbolGlyph($r('sys.symbol.wrench_and_screwdriver'))
            .fontSize(13)
            .fontColor([this.store.palette.fgMuted])
        }
        Text(this.item.title.length > 0 ? this.item.title : 'Tool step')
          .attributeModifier(
            orbitTextMono(
              this.item.status === 'failed' || this.item.status === 'denied'
                ? this.store.palette.statusDanger
                : this.store.palette.fgSecondary
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (this.liveStepElapsedLabel.length > 0) {
          Text(this.liveStepElapsedLabel)
            .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
        }
        if (this.hasExpandableDetail) {
          OrbitDisclosureChevron({
            expanded: this.effectiveExpanded,
            iconSize: 12,
            slotSize: 16,
            iconColor: this.store.palette.fgMuted
          })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
      .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.handleRowTap();
      })
    }
  }

  @Builder
  private renderExpandedToolDetail(desc: ToolStepDescriptorDto | null) {
    if (this.item.diffFiles.length > 0) {
      Column({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          ForEach(
            this.miniDiffPreviewRows,
            (row: MiniDiffPreviewRow) => {
              if (row.isFileHeader) {
                Text(stripWorkspacePrefix(row.filePath, this.store.activeCwd))
                  .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Bold))
                  .padding({ top: OrbitTokens.SPACE_XS, bottom: 2 })
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              } else if (row.line !== null) {
                Text(
                  row.line.kind === 'hunk_header' || row.line.kind === 'meta'
                    ? row.line.content
                    : `${row.line.kind === 'added' ? '+' : row.line.kind === 'removed' ? '-' : ' '} ${row.line.content}`
                )
                  .attributeModifier(
                    orbitTextMono(
                      row.line.kind === 'added'
                        ? this.store.palette.statusDirect
                        : row.line.kind === 'removed'
                          ? this.store.palette.statusDanger
                          : row.line.kind === 'hunk_header' || row.line.kind === 'meta'
                            ? this.store.palette.fgMuted
                            : this.store.palette.fgSecondary
                    )
                  )
                  .width('100%')
                  .copyOption(CopyOptions.LocalDevice)
                  .backgroundColor(
                    row.line.kind === 'added'
                      ? this.store.palette.diffAddedBg
                      : row.line.kind === 'removed'
                        ? this.store.palette.diffRemovedBg
                        : Color.Transparent
                  )
                  .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            },
            (row: MiniDiffPreviewRow): string => row.key
          )
        }
        .width('100%')

        Row({ space: OrbitTokens.SPACE_SM }) {
          if (desc !== null && desc.open_path !== null && desc.open_path.length > 0) {
            Button($r('app.string.action_open'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface)
              )
              .height(OrbitTokens.HIT_COMPACT)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
              .onClick(() => {
                if (desc.open_path !== null) {
                  this.store.openFileExplorer(desc.open_path);
                }
              })
          }
          OrbitCopyIconButton({
            content: this.fullStepSnippet,
            toastLabel: 'Copied diff snippet',
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
          Button('Inspect Full Diff', { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
            )
            .height(OrbitTokens.HIT_COMPACT)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .onClick(() => {
              this.store.openGitInspector(this.firstDiffFilePath);
            })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
      }
      .width('100%')
      .padding(OrbitTokens.SPACE_SM)
      .backgroundColor(this.store.palette.code)
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({
        width: OrbitTokens.HAIRLINE,
        color: this.item.isTrailingFailure ? this.store.palette.statusDanger : this.store.palette.hairline
      })
    } else {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          if (desc !== null && desc.open_path !== null && desc.open_path.length > 0) {
            Button($r('app.string.action_open'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface)
              )
              .height(OrbitTokens.CONTROL_PILL_SM)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
              .onClick(() => {
                if (desc.open_path !== null) {
                  this.store.openFileExplorer(desc.open_path);
                }
              })
          }
          Blank()
          OrbitCopyIconButton({
            content: this.fullStepSnippet,
            toastLabel: 'Copied step detail',
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Text(this.fullStepSnippet)
          .attributeModifier(orbitTextMono(this.store.palette.fgPrimary))
          .width('100%')
          .copyOption(CopyOptions.LocalDevice)
          .maxLines(14)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding(OrbitTokens.SPACE_SM)
      .backgroundColor(
        this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied'
          ? this.store.palette.statusDangerSoft
          : this.store.palette.code
      )
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({
        width: OrbitTokens.HAIRLINE,
        color:
          this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied'
            ? this.store.palette.statusDanger
            : this.store.palette.hairline
      })
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_XS }) {
      this.renderDescriptorRow(this.item.stepDescriptor)

      if (this.effectiveExpanded) {
        Column() {
          this.renderExpandedToolDetail(this.item.stepDescriptor)
        }
        .width('100%')
        .clip(true)
      }

      if (this.item.showStallBanner) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
            .fontSize(13)
            .fontColor([this.store.palette.statusWarning])
          Text($r('app.string.stage_stalled_hint'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Button($r('app.string.stage_interrupt_and_continue'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.listCard)
            )
            .height(OrbitTokens.CONTROL_PILL_SM)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.borderDefault })
            .onClick(() => {
              this.store.interruptAndContinueCurrentAgent();
            })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .backgroundColor(this.store.palette.statusWarningSoft)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
        .alignItems(VerticalAlign.Center)
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
  }
}
