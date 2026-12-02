import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2ItemOptions,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import {
  ProviderModelSpecDto,
  ThinkingOptionSpecDto,
  formatEffortLabel,
  formatProviderLabel,
  formatShortEffortLabel
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitTokens,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';

@ComponentV2
export struct OrbitProviderBrandIcon {
  @Param provider: string = 'antigravity';
  @Param iconSize: number = 16;

  private providerResource(): Resource {
    if (this.provider === 'codex') {
      return $r('app.media.provider_codex');
    }
    if (this.provider === 'claude_code' || this.provider === 'claude') {
      return $r('app.media.provider_claude');
    }
    return $r('app.media.provider_antigravity');
  }

  build() {
    Image(this.providerResource())
      .width(this.iconSize)
      .height(this.iconSize)
      .objectFit(ImageFit.Contain)
      .interpolation(ImageInterpolation.High)
      .draggable(false)
  }
}

@ComponentV2
export struct ModelPickerSheet {
  private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  @Computed
  get isNewSession(): boolean {
    return this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0;
  }

  @Computed
  get detectedProviders(): string[] {
    const detail = this.store.currentHostDetail;
    if (detail !== null && detail.host.available_providers.length > 0) {
      const unique: string[] = [];
      for (let i = 0; i < detail.host.available_providers.length; i++) {
        const p = detail.host.available_providers[i];
        if (!unique.includes(p)) {
          unique.push(p);
        }
      }
      if (unique.length > 0) {
        return unique;
      }
    }
    return ['antigravity', 'codex', 'claude_code'];
  }

  @Computed
  get showAgentSwitcher(): boolean {
    return this.isNewSession && this.detectedProviders.length > 1;
  }

  @Computed
  get providerModels(): ProviderModelSpecDto[] {
    return this.store.modelsForProvider(this.store.composerProvider);
  }

  @Computed
  get activeModelSpec(): ProviderModelSpecDto | null {
    const models = this.providerModels;
    for (let i = 0; i < models.length; i++) {
      if (models[i].id === this.store.composerModel) {
        return models[i];
      }
    }
    for (let i = 0; i < models.length; i++) {
      if (models[i].is_default) {
        return models[i];
      }
    }
    return models.length > 0 ? models[0] : null;
  }

  @Computed
  get availableEfforts(): ThinkingOptionSpecDto[] {
    const active = this.activeModelSpec;
    if (active !== null && active.thinking_options.length > 0) {
      return active.thinking_options;
    }
    return [];
  }

  @Computed
  get activeProviderIndex(): number {
    const idx = this.detectedProviders.indexOf(this.store.composerProvider);
    return idx >= 0 ? idx : 0;
  }

  @Computed
  get providerSegmentItems(): SegmentButtonV2Items {
    const provs = this.detectedProviders;
    const opts: SegmentButtonV2ItemOptions[] = [];
    for (let i = 0; i < provs.length; i++) {
      const prov = provs[i];
      opts.push({
        text: prov === 'antigravity' ? 'Antigravity' : formatProviderLabel(prov)
      });
    }
    return new SegmentButtonV2Items(opts);
  }

  @Computed
  get activeEffortSlug(): string {
    const active = this.activeModelSpec;
    if (active !== null) {
      return this.resolvedEffortSlugForRow(active).trim().toLowerCase();
    }
    const efforts = this.availableEfforts;
    if (efforts.length === 0) {
      return '';
    }
    return efforts[0].effort.trim().toLowerCase();
  }

  @Computed
  get activeEffortIndex(): number {
    const slug = this.activeEffortSlug;
    const efforts = this.availableEfforts;
    for (let i = 0; i < efforts.length; i++) {
      if (efforts[i].effort.trim().toLowerCase() === slug) {
        return i;
      }
    }
    return 0;
  }

  @Computed
  get effortSegmentItems(): SegmentButtonV2Items {
    const efforts = this.availableEfforts;
    const count = efforts.length;
    const opts: SegmentButtonV2ItemOptions[] = [];
    for (let i = 0; i < count; i++) {
      const opt = efforts[i];
      opts.push({
        text: count >= 4
          ? formatShortEffortLabel(opt.effort)
          : (opt.label.trim().length > 0 ? opt.label.trim() : formatEffortLabel(opt.effort))
      });
    }
    return new SegmentButtonV2Items(opts);
  }

  @Computed
  get activeEffortDescription(): string {
    const eff = this.activeEffortSlug;
    const opts = this.availableEfforts;
    for (let i = 0; i < opts.length; i++) {
      if (
        opts[i].effort.toLowerCase() === eff &&
        opts[i].description !== undefined &&
        opts[i].description !== null &&
        opts[i].description!.trim().length > 0
      ) {
        return opts[i].description!.trim();
      }
    }
    return this.store.effortDescriptionText(eff);
  }

  private isSelectedModel(spec: ProviderModelSpecDto): boolean {
    const active = this.activeModelSpec;
    if (active !== null) {
      return active.id === spec.id;
    }
    return this.store.composerModel === spec.id;
  }

  private cleanModelLabel(spec: ProviderModelSpecDto): string {
    if (this.store.composerProvider === 'claude_code' && spec.label.startsWith('Claude ')) {
      const stripped = spec.label.substring('Claude '.length).trim();
      if (stripped.length > 0) {
        return stripped;
      }
    }
    return spec.label;
  }

  private resolvedEffortSlugForRow(spec: ProviderModelSpecDto): string {
    if (spec.thinking_options.length === 0) {
      return '';
    }
    const isActive = this.isSelectedModel(spec);
    const resolved = this.store.resolveModelSelectionFromCore(
      this.store.composerProvider,
      spec.id,
      isActive ? this.store.composerEffort : ''
    );
    const eff = resolved?.selected_effort ?? '';
    if (eff.length > 0) {
      return eff;
    }
    return spec.thinking_options[0].effort;
  }

  private resolvedEffortForRow(spec: ProviderModelSpecDto): string {
    const slug = this.resolvedEffortSlugForRow(spec);
    return slug.length > 0 ? formatEffortLabel(slug) : '';
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      // Top Native HarmonyOS 7 CapsuleSegmentButtonV2 Provider Switcher
      if (this.showAgentSwitcher) {
        Row() {
          CapsuleSegmentButtonV2({
            items: this.providerSegmentItems,
            selectedIndex: this.activeProviderIndex,
            onItemClicked: (idx: number) => {
              const provs = this.detectedProviders;
              if (idx >= 0 && idx < provs.length) {
                this.store.switchDraftProvider(provs[idx]);
              }
            },
            itemFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
            itemSelectedFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
            itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
            itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
            itemMaxFontScale: 1.3,
            itemMinHeight: LengthMetrics.vp(OrbitTokens.CONTROL_PILL_MD),
            itemPadding: {
              top: LengthMetrics.vp(OrbitTokens.SPACE_XS),
              bottom: LengthMetrics.vp(OrbitTokens.SPACE_XS),
              start: LengthMetrics.vp(OrbitTokens.SPACE_XS),
              end: LengthMetrics.vp(OrbitTokens.SPACE_XS)
            }
          })
            .width('100%')
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      }

      // Provider Header Row + Native Refresh Circle Button
      Row({ space: OrbitTokens.SPACE_SM }) {
        OrbitProviderBrandIcon({ provider: this.store.composerProvider, iconSize: 15 })
        Text(formatProviderLabel(this.store.composerProvider))
          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
          .maxLines(1)
        Blank()
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 14,
            iconColor: this.store.palette.iconSecondary
          })
        }
        .width(OrbitTokens.CONTROL_PILL_MD)
        .height(OrbitTokens.CONTROL_PILL_MD)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.model_picker_refresh_a11y'))
        .onClick(() => {
          this.store.refreshModelsAndQuotas(true);
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      // Native Model List
      Scroll() {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          ForEach(
            this.providerModels,
            (spec: ProviderModelSpecDto) => {
              Button({ type: ButtonType.Normal, stateEffect: true }) {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Text(this.cleanModelLabel(spec))
                      .attributeModifier(
                        orbitTextSubhead(
                          this.store.palette.fgPrimary,
                          this.isSelectedModel(spec) ? FontWeight.Medium : FontWeight.Normal
                        )
                      )
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .flexShrink(1)

                    if (this.resolvedEffortForRow(spec).length > 0) {
                      Text(this.resolvedEffortForRow(spec))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                        .maxLines(1)
                        .flexShrink(0)
                    }
                  }
                  .layoutWeight(1)
                  .alignItems(VerticalAlign.Center)

                  if (this.isSelectedModel(spec)) {
                    OrbitIcon({
                      icon: $r('app.media.ic_lucide_check'),
                      iconSize: 15,
                      iconColor: this.store.palette.accentPrimary
                    })
                  }
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
              .borderRadius(OrbitTokens.RADIUS_MD)
              .backgroundColor(
                this.isSelectedModel(spec) ? this.store.palette.subtleSurface : Color.Transparent
              )
              .onClick(() => {
                if (this.isSelectedModel(spec)) {
                  this.store.triggerHapticPreset('selection');
                  this.store.showModelPickerSheet = false;
                  return;
                }
                const targetEffort = this.resolvedEffortSlugForRow(spec);
                this.store.applyProviderModelEffort(
                  this.store.composerProvider,
                  spec.id,
                  targetEffort
                );
                if (spec.thinking_options.length === 0) {
                  this.store.showModelPickerSheet = false;
                }
              })
            },
            (spec: ProviderModelSpecDto) => `${this.store.composerProvider}_${spec.id}`
          )
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
      }
      .width('100%')
      .constraintSize({ maxHeight: 240 })
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)

      // Pinned Bottom Native HarmonyOS 7 CapsuleSegmentButtonV2 Thinking Switcher
      if (this.availableEfforts.length > 0) {
        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(this.store.palette.hairline)
          .margin({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })

        Column({ space: OrbitTokens.SPACE_SM }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.model_picker_thinking'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
            Blank()
            if (this.activeEffortDescription.length > 0) {
              Text(this.activeEffortDescription)
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: '68%' })
            }
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })

          CapsuleSegmentButtonV2({
            items: this.effortSegmentItems,
            selectedIndex: this.activeEffortIndex,
            onItemClicked: (idx: number) => {
              const opts = this.availableEfforts;
              if (idx >= 0 && idx < opts.length) {
                this.store.selectEffort(opts[idx].effort);
              }
            },
            itemFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
            itemSelectedFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
            itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
            itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
            itemMaxFontScale: 1.25,
            itemMinHeight: LengthMetrics.vp(OrbitTokens.CONTROL_PILL_MD),
            itemPadding: {
              top: LengthMetrics.vp(OrbitTokens.SPACE_XS),
              bottom: LengthMetrics.vp(OrbitTokens.SPACE_XS),
              start: LengthMetrics.vp(OrbitTokens.SPACE_XS),
              end: LengthMetrics.vp(OrbitTokens.SPACE_XS)
            }
          })
            .width('100%')
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      }
    }
    .width(Math.min(276, Math.max(244, this.store.windowWidthVp - 32)))
    .padding({ top: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_MD })
  }
}
