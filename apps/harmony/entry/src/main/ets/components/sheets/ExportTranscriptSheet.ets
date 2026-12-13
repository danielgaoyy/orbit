import { ExportedTranscriptDto } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitSurfaceModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInteractiveRowBg,
  orbitSwitchPointColor,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard
} from '../common/OrbitCommonControls';

interface ExportFormatOption {
  id: string;
  label: Resource;
}

const EXPORT_FORMAT_OPTIONS: ExportFormatOption[] = [
  { id: 'markdown', label: $r('app.string.export_format_md') },
  { id: 'json', label: $r('app.string.export_format_json') },
  { id: 'html', label: $r('app.string.export_format_html') }
];

const EXPORT_PREVIEW_MAX_CHARS: number = 4000;

@ComponentV2
export struct ExportTranscriptSheet {
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Event onClose: () => void = (): void => {};

  @Local private selectedFormat: string = 'markdown';
  @Local private includeThinking: boolean = false;
  @Local private includeToolCalls: boolean = true;
  @Local private includeTimestamps: boolean = true;
  @Local private previewResult: ExportedTranscriptDto | null = null;
  @Local private previewSnippet: string = '';
  @Local private generating: boolean = true;

  private exportTimerId: number = -1;
  private exportSeq: number = 0;
  private disposed: boolean = false;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.disposed = false;
    this.scheduleRegeneratePreview();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.exportSeq += 1;
    this.clearExportTimer();
  }

  private clearExportTimer(): void {
    if (this.exportTimerId !== -1) {
      clearTimeout(this.exportTimerId);
      this.exportTimerId = -1;
    }
  }

  private scheduleRegeneratePreview(): void {
    this.clearExportTimer();
    this.exportSeq += 1;
    const seq = this.exportSeq;
    this.generating = true;
    this.exportTimerId = setTimeout((): void => {
      this.exportTimerId = -1;
      if (this.disposed || seq !== this.exportSeq) {
        return;
      }
      this.regeneratePreview();
      this.generating = false;
    }, 0);
  }

  private dismissSheet(): void {
    this.onClose();
  }

  private regeneratePreview(): void {
    const res = this.store.exportCurrentSessionTranscript(
      this.selectedFormat,
      this.includeThinking,
      this.includeToolCalls,
      this.includeTimestamps,
      this.hostId,
      this.agentId
    );
    this.previewResult = res;
    if (res === null) {
      this.previewSnippet = '';
    } else if (res.content.length > EXPORT_PREVIEW_MAX_CHARS) {
      this.previewSnippet = `${res.content.substring(0, EXPORT_PREVIEW_MAX_CHARS)}\n…`;
    } else {
      this.previewSnippet = res.content;
    }
  }

  private formatSizeLabel(bytes: number): string {
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    if (bytes >= 1024 * 1024) {
      return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
    }
    return `${(bytes / 1024).toFixed(1)} KB`;
  }

  private selectFormat(nextFormat: string): void {
    if (this.selectedFormat === nextFormat) {
      return;
    }
    this.selectedFormat = nextFormat;
    this.store.triggerHapticPreset('selection');
    this.scheduleRegeneratePreview();
  }

  private toggleThinking(nextVal: boolean): void {
    if (nextVal === this.includeThinking) {
      return;
    }
    this.includeThinking = nextVal;
    this.store.triggerHapticPreset('selection');
    this.scheduleRegeneratePreview();
  }

  private toggleToolCalls(nextVal: boolean): void {
    if (nextVal === this.includeToolCalls) {
      return;
    }
    this.includeToolCalls = nextVal;
    this.store.triggerHapticPreset('selection');
    this.scheduleRegeneratePreview();
  }

  private toggleTimestamps(nextVal: boolean): void {
    if (nextVal === this.includeTimestamps) {
      return;
    }
    this.includeTimestamps = nextVal;
    this.store.triggerHapticPreset('selection');
    this.scheduleRegeneratePreview();
  }

  @Computed
  get cardSurfaceMod(): OrbitSurfaceModifier {
    return OrbitTheme.raisedCard(this.store.palette);
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.export_title'),
        subtitle: this.previewResult !== null
          ? $r(
            'app.string.export_subtitle_meta',
            this.previewResult.suggested_filename,
            this.previewResult.turn_count,
            this.formatSizeLabel(this.previewResult.byte_len)
          )
          : '',
        onClose: (): void => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.dismissSheet();
        }
      })

      Column({ space: OrbitTokens.SPACE_MD }) {
        // Format selector row
        Row({ space: OrbitTokens.SPACE_XS }) {
          Repeat<ExportFormatOption>(EXPORT_FORMAT_OPTIONS)
            .each((ri: RepeatItem<ExportFormatOption>): void => {
              Button(ri.item.label, { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(
                    this.selectedFormat === ri.item.id
                      ? this.store.palette.onAccent
                      : this.store.palette.fgPrimary,
                    this.selectedFormat === ri.item.id
                      ? this.store.palette.accentPrimaryFill
                      : this.store.palette.listCard
                  )
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
                .border(
                  this.selectedFormat === ri.item.id
                    ? { width: 0, color: Color.Transparent }
                    : { width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline }
                )
                .accessibilitySelected(this.selectedFormat === ri.item.id)
                .onClick((): void => {
                  this.selectFormat(ri.item.id);
                })
            })
            .key((opt: ExportFormatOption): string => opt.id)
        }
        .width('100%')

        // Option toggles
        Column({ space: 0 }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.export_include_thinking'))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.includeThinking })
              .selectedColor(this.store.palette.accentPrimaryFill)
              .switchPointColor(orbitSwitchPointColor(this.includeThinking))
              .accessibilityText($r('app.string.export_include_thinking'))
              .onChange((val: boolean): void => {
                this.toggleThinking(val);
              })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .attributeModifier(orbitInteractiveRowBg(Color.Transparent, this.store.palette.subtleSurface))
          .alignItems(VerticalAlign.Center)
          .onClick((): void => {
            this.toggleThinking(!this.includeThinking);
          })

          Divider()
            .strokeWidth(OrbitTokens.HAIRLINE)
            .color(this.store.palette.hairline)
            .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })

          Row({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.export_include_tools'))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.includeToolCalls })
              .selectedColor(this.store.palette.accentPrimaryFill)
              .switchPointColor(orbitSwitchPointColor(this.includeToolCalls))
              .accessibilityText($r('app.string.export_include_tools'))
              .onChange((val: boolean): void => {
                this.toggleToolCalls(val);
              })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .attributeModifier(orbitInteractiveRowBg(Color.Transparent, this.store.palette.subtleSurface))
          .alignItems(VerticalAlign.Center)
          .onClick((): void => {
            this.toggleToolCalls(!this.includeToolCalls);
          })

          Divider()
            .strokeWidth(OrbitTokens.HAIRLINE)
            .color(this.store.palette.hairline)
            .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })

          Row({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.export_include_timestamps'))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.includeTimestamps })
              .selectedColor(this.store.palette.accentPrimaryFill)
              .switchPointColor(orbitSwitchPointColor(this.includeTimestamps))
              .accessibilityText($r('app.string.export_include_timestamps'))
              .onChange((val: boolean): void => {
                this.toggleTimestamps(val);
              })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .attributeModifier(orbitInteractiveRowBg(Color.Transparent, this.store.palette.subtleSurface))
          .alignItems(VerticalAlign.Center)
          .onClick((): void => {
            this.toggleTimestamps(!this.includeTimestamps);
          })
        }
        .width('100%')
        .borderRadius(OrbitTokens.RADIUS_LG)
        .clip(true)
        .attributeModifier(this.cardSurfaceMod)

        if (this.generating && this.previewResult === null) {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              OrbitSpinner({
                spinnerSize: 18,
                tone: 'secondary'
              })
              Text($r('app.string.common_loading'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .constraintSize({ minHeight: '100%' })
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        } else if (this.previewResult !== null) {
          Scroll() {
            Text(this.previewSnippet)
              .attributeModifier(orbitTextMono(this.store.palette.fgSecondary))
              .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)
              .copyOption(CopyOptions.LocalDevice)
              .width('100%')
              .padding(OrbitTokens.SPACE_SM)
          }
          .align(Alignment.TopStart)
          .width('100%')
          .layoutWeight(1)
          .opacity(this.generating ? 0.6 : 1)
          .backgroundColor(this.store.palette.code)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        } else {
          Scroll() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              SymbolGlyph($r('sys.symbol.doc_text'))
                .fontSize(28)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([this.store.palette.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text($r('app.string.export_empty_hint'))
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
        }

        Button($r('app.string.export_copy_action'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
          )
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({
            left: OrbitTokens.SPACE_LG,
            right: OrbitTokens.SPACE_LG,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .enabled(!this.generating && this.previewResult !== null && this.previewResult.content.length > 0)
          .onClick((): void => {
            if (this.previewResult !== null) {
              this.store.copyToClipboard(
                this.previewResult.content,
                $r('app.string.export_copied_filename', this.previewResult.suggested_filename)
              );
              this.dismissSheet();
            }
          })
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
