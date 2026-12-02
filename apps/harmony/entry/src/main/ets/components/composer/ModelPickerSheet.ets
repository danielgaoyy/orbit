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
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';

@ComponentV2
export struct OrbitProviderBrandIcon {
  @Param provider: string = 'antigravity';
  @Param iconSize: number = 16;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private brandedImageResource(): Resource | null {
    const clean = this.provider.trim().toLowerCase();
    if (clean === 'codex' || clean === 'openai') {
      return $r('app.media.provider_codex');
    }
    if (clean === 'claude_code' || clean === 'claude-code' || clean === 'claude') {
      return $r('app.media.provider_claude');
    }
    if (clean === 'antigravity' || clean === 'agy' || clean.length === 0) {
      return $r('app.media.provider_antigravity');
    }
    return null;
  }

  private fallbackSymbolResource(): Resource {
    const clean = this.provider.trim().toLowerCase();
    if (clean === 'gemini_cli' || clean === 'gemini-cli' || clean === 'gemini') {
      return $r('app.media.ic_lucide_sparkles');
    }
    if (
      clean === 'opencode' ||
      clean === 'open_code' ||
      clean === 'open-code' ||
      clean === 'pi' ||
      clean === 'pi-coding-agent' ||
      clean === 'pi_coding_agent' ||
      clean === 'cline' ||
      clean === 'goose' ||
      clean === 'kimi' ||
      clean === 'kimi_cli' ||
      clean === 'kimi-cli' ||
      clean === 'cursor_agent' ||
      clean === 'cursor-agent' ||
      clean === 'cursor' ||
      clean === 'copilot' ||
      clean === 'github_copilot' ||
      clean === 'github-copilot' ||
      clean === 'mistral_vibe' ||
      clean === 'mistral-vibe' ||
      clean === 'vibe' ||
      clean === 'augment' ||
      clean === 'auggie'
    ) {
      return $r('app.media.ic_lucide_terminal');
    }
    return $r('app.media.ic_lucide_bot');
  }

  build() {
    if (this.brandedImageResource() !== null) {
      Image(this.brandedImageResource()!)
        .width(this.iconSize)
        .height(this.iconSize)
        .objectFit(ImageFit.Contain)
        .interpolation(ImageInterpolation.High)
        .draggable(false)
    } else {
      OrbitIcon({
        icon: this.fallbackSymbolResource(),
        iconSize: this.iconSize,
        iconColor: this.store.palette.iconPrimary
      })
    }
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

  private isSelectedProvider(provider: string): boolean {
    const provs = this.detectedProviders;
    const active = provs.includes(this.store.composerProvider)
      ? this.store.composerProvider
      : (provs.length > 0 ? provs[0] : '');
    return active === provider;
  }

  private isSelectedEffort(opt: ThinkingOptionSpecDto): boolean {
    return opt.effort.trim().toLowerCase() === this.activeEffortSlug;
  }

  private localizedEffortResource(effort: string, compact: boolean): ResourceStr {
    const clean = effort.trim().toLowerCase();
    if (clean === 'off') {
      return $r('app.string.effort_off');
    }
    if (clean === 'low') {
      return $r('app.string.effort_low');
    }
    if (clean === 'medium') {
      return $r('app.string.effort_medium');
    }
    if (clean === 'high') {
      return $r('app.string.effort_high');
    }
    if (clean === 'xhigh' || clean === 'extra_high') {
      return compact ? $r('app.string.effort_xhigh_short') : $r('app.string.effort_xhigh');
    }
    if (clean === 'max') {
      return $r('app.string.effort_max');
    }
    if (clean === 'ultra') {
      return $r('app.string.effort_ultra');
    }
    return compact ? formatShortEffortLabel(effort) : formatEffortLabel(effort);
  }

  private effortFullLabel(opt: ThinkingOptionSpecDto): ResourceStr {
    const slug = opt.effort.trim().toLowerCase();
    if (
      slug === 'off' ||
      slug === 'low' ||
      slug === 'medium' ||
      slug === 'high' ||
      slug === 'xhigh' ||
      slug === 'extra_high' ||
      slug === 'max' ||
      slug === 'ultra'
    ) {
      return this.localizedEffortResource(slug, false);
    }
    return opt.label.trim().length > 0 ? opt.label.trim() : formatEffortLabel(opt.effort);
  }

  private effortSegmentLabel(opt: ThinkingOptionSpecDto): ResourceStr {
    return this.localizedEffortResource(opt.effort, this.availableEfforts.length >= 4);
  }

  @Computed
  get activeEffortDescription(): ResourceStr {
    const eff = this.activeEffortSlug;
    if (eff === 'off') {
      return $r('app.string.effort_desc_off');
    }
    if (eff === 'low') {
      return $r('app.string.effort_desc_low');
    }
    if (eff === 'medium') {
      return $r('app.string.effort_desc_medium');
    }
    if (eff === 'high') {
      return $r('app.string.effort_desc_high');
    }
    if (eff === 'xhigh' || eff === 'extra_high') {
      return $r('app.string.effort_desc_xhigh');
    }
    if (eff === 'max') {
      return $r('app.string.effort_desc_max');
    }
    if (eff === 'ultra') {
      return $r('app.string.effort_desc_ultra');
    }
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
      // Top Icon-Only Provider Segmented Switcher
      if (this.showAgentSwitcher) {
        Row() {
          Row({ space: OrbitTokens.SPACE_MICRO }) {
            ForEach(
              this.detectedProviders,
              (prov: string) => {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Row() {
                    OrbitProviderBrandIcon({ provider: prov, iconSize: 18 })
                      .opacity(this.isSelectedProvider(prov) ? 1 : 0.72)
                  }
                  .width('100%')
                  .height('100%')
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                }
                .layoutWeight(1)
                .height(OrbitTokens.CONTROL_PILL_MD)
                .padding(0)
                .backgroundColor(
                  this.isSelectedProvider(prov)
                    ? this.store.palette.accentPrimaryFill
                    : Color.Transparent
                )
                .accessibilityText(formatProviderLabel(prov))
                .accessibilitySelected(this.isSelectedProvider(prov))
                .onClick(() => {
                  this.store.switchDraftProvider(prov);
                })
              },
              (prov: string): string => `provider_tab_${prov}`
            )
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_MICRO)
          .borderRadius(999)
          .backgroundColor(this.store.palette.recessed)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .alignItems(VerticalAlign.Center)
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
      .align(Alignment.TopStart)
      .width('100%')
      .constraintSize({ maxHeight: 240 })
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)

      // Pinned Bottom Thinking Segmented Switcher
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
            if (typeof this.activeEffortDescription !== 'string' || this.activeEffortDescription.length > 0) {
              Text(this.activeEffortDescription)
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: '68%' })
            }
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })

          Row({ space: OrbitTokens.SPACE_MICRO }) {
            ForEach(
              this.availableEfforts,
              (opt: ThinkingOptionSpecDto) => {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Row() {
                    Text(this.effortSegmentLabel(opt))
                      .fontSize(OrbitTokens.FONT_META)
                      .fontWeight(this.isSelectedEffort(opt) ? FontWeight.Medium : FontWeight.Normal)
                      .fontColor(
                        this.isSelectedEffort(opt)
                          ? this.store.palette.onAccent
                          : this.store.palette.fgSecondary
                      )
                      .maxFontScale(1.25)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .textAlign(TextAlign.Center)
                  }
                  .width('100%')
                  .height('100%')
                  .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_XS })
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                }
                .layoutWeight(1)
                .height(OrbitTokens.CONTROL_PILL_MD)
                .padding(0)
                .backgroundColor(
                  this.isSelectedEffort(opt)
                    ? this.store.palette.accentPrimaryFill
                    : Color.Transparent
                )
                .accessibilityText(formatEffortLabel(opt.effort))
                .accessibilitySelected(this.isSelectedEffort(opt))
                .onClick(() => {
                  this.store.selectEffort(opt.effort);
                })
              },
              (opt: ThinkingOptionSpecDto): string => `effort_tab_${opt.effort}`
            )
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_MICRO)
          .borderRadius(999)
          .backgroundColor(this.store.palette.recessed)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      }
    }
    .width(Math.min(276, Math.max(244, this.store.windowWidthVp - 32)))
    .padding({ top: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_MD })
  }
}
