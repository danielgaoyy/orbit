import { LengthMetrics } from '@kit.ArkUI';
import { OrbitHapticPreset } from '../../model/OrbitDeviceBridge';
import {
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  ThinkingOptionSpecDto,
  formatProviderLabel
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitInteractiveRowBg
} from '../../theme/OrbitTokens';
import {
  OrbitEffortSlider,
  orbitEffortFullLabelResource,
  orbitEffortShortLabelResource,
  orbitEffortTierVisualSpec
} from './OrbitEffortSlider';
import { normalizeEffortSliderSlug } from './OrbitEffortSliderLogic';
import {
  formatCleanModelLabel,
  resolveActiveModelSpec,
  resolveLocalSupportedEffort
} from './ModelPickerLogic';

function normalizeEffortSlug(raw: string): string {
  return normalizeEffortSliderSlug(raw);
}

/**
 * Shared localized compact effort label (`effort_short_*`) used by `OmniComposer` and
 * `ModelPickerSheet` so narrow phone widths at 1.45x font scale stay readable across locales.
 */
export function localizedShortEffortResource(
  effort: string,
  fallbackLabel?: string
): ResourceStr {
  return orbitEffortShortLabelResource(effort, fallbackLabel);
}

function resolveProviderMonogram(provider: string): string {
  const clean = provider.trim().toLowerCase();
  if (clean === 'opencode' || clean === 'open_code' || clean === 'open-code') {
    return 'OC';
  }
  if (clean === 'pi' || clean === 'pi-coding-agent' || clean === 'pi_coding_agent') {
    return 'PI';
  }
  if (clean === 'cline') {
    return 'CL';
  }
  if (clean === 'goose') {
    return 'GS';
  }
  if (clean === 'kimi' || clean === 'kimi_cli' || clean === 'kimi-cli') {
    return 'KM';
  }
  if (clean === 'cursor_agent' || clean === 'cursor-agent' || clean === 'cursor') {
    return 'CU';
  }
  if (
    clean === 'copilot' ||
    clean === 'github_copilot' ||
    clean === 'github-copilot' ||
    clean === 'gh-copilot'
  ) {
    return 'CP';
  }
  if (
    clean === 'mistral_vibe' ||
    clean === 'mistral-vibe' ||
    clean === 'vibe' ||
    clean === 'vibe_acp' ||
    clean === 'vibe-acp'
  ) {
    return 'VB';
  }
  if (
    clean === 'augment' ||
    clean === 'auggie' ||
    clean === 'augment_code' ||
    clean === 'augment-code'
  ) {
    return 'AU';
  }
  if (
    clean === 'dsh' ||
    clean === 'deepseek' ||
    clean === 'deepseek-harness' ||
    clean === 'deepseek_harness'
  ) {
    return 'DS';
  }
  if (clean === 'acp') {
    return 'AC';
  }
  const raw = clean.startsWith('acp:')
    ? provider.trim().slice(4).trim()
    : formatProviderLabel(provider).trim();
  const words = raw
    .split(/[\s\-_/:]+/)
    .filter((w: string): boolean => w.length > 0);
  if (words.length >= 2) {
    return `${words[0].charAt(0)}${words[1].charAt(0)}`.toUpperCase();
  }
  if (words.length === 1) {
    const compact = words[0].replace(/[^A-Za-z0-9]/g, '');
    const src = compact.length > 0 ? compact : words[0];
    return src.slice(0, 2).toUpperCase();
  }
  return 'AI';
}

@ComponentV2
export struct OrbitProviderBrandIcon {
  @Param provider: string = 'antigravity';
  @Param iconSize: number = 16;
  @Param fallbackIconColor: ResourceColor = ORBIT_COLOR.iconPrimary;

  @Computed
  get brandedResource(): Resource | null {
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

  private isGeminiFallback(): boolean {
    const clean = this.provider.trim().toLowerCase();
    return clean === 'gemini_cli' || clean === 'gemini-cli' || clean === 'gemini';
  }

  private monogramLabel(): string {
    return resolveProviderMonogram(this.provider);
  }

  build() {
    if (this.brandedResource !== null) {
      Image(this.brandedResource as Resource)
        .width(this.iconSize)
        .height(this.iconSize)
        .objectFit(ImageFit.Contain)
        .interpolation(ImageInterpolation.High)
        .draggable(false)
        .flexShrink(0)
    } else if (this.isGeminiFallback()) {
      SymbolGlyph($r('sys.symbol.wand_and_stars'))
        .fontSize(this.iconSize)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([this.fallbackIconColor])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .flexShrink(0)
    } else {
      Stack({ alignContent: Alignment.Center }) {
        Row()
          .width(this.iconSize)
          .height(this.iconSize)
          .borderRadius(Math.max(3, Math.round(this.iconSize * 0.25)))
          .border({ width: OrbitTokens.HAIRLINE, color: this.fallbackIconColor })
          .opacity(0.38)
        Text(this.monogramLabel())
          .fontFamily(OrbitTokens.FAMILY_MONO)
          .fontSize(Math.max(7, Math.round(this.iconSize * 0.48)))
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fallbackIconColor)
          .minFontScale(1)
          .maxFontScale(1)
          .maxLines(1)
          .textAlign(TextAlign.Center)
      }
      .width(this.iconSize)
      .height(this.iconSize)
      .flexShrink(0)
    }
  }
}

@ComponentV2
export struct ModelPickerSheet {
  @Param customMode: boolean = false;
  @Param customHostId: string = '';
  @Param customAgentId: string = '';
  @Param customProvider: string = '';
  @Param customModel: string = '';
  @Param customEffort: string = '';
  @Param forceShowProviderSwitcher: boolean = false;
  @Event onSelectProvider: (provider: string) => void = (_provider: string): void => {};
  @Event onSelectModelEffort: (provider: string, model: string, effort: string) => void = (
    _provider: string,
    _model: string,
    _effort: string
  ): void => {};
  @Event onSelectEffort: (effort: string) => void = (_effort: string): void => {};
  @Event onRequestClose: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  private sheetMounted: boolean = false;

  @Computed
  get effectiveHostId(): string {
    if (this.customMode && this.customHostId.trim().length > 0) {
      return this.customHostId.trim();
    }
    return this.store.selectedHostId;
  }

  @Computed
  get effectiveProvider(): string {
    if (this.customMode && this.customProvider.trim().length > 0) {
      return this.customProvider.trim();
    }
    return this.store.composerProvider;
  }

  @Computed
  get effectiveModel(): string {
    if (this.customMode) {
      return this.customModel;
    }
    return this.store.composerModel;
  }

  @Computed
  get effectiveEffort(): string {
    if (this.customMode) {
      return this.customEffort;
    }
    return this.store.composerEffort;
  }

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: `model_picker:${this.effectiveHostId}`,
        focusCooldownMs: 15_000,
        pollIntervalMs: 30_000,
        shouldSkip: (): boolean => !this.sheetMounted || this.effectiveHostId.trim().length === 0,
        onRevalidate: async (): Promise<void> => {
          const targetHost = this.effectiveHostId.trim();
          if (this.customMode && targetHost.length > 0 && targetHost !== this.store.selectedHostId.trim()) {
            this.store.refreshModelsForHostSilent(targetHost, false);
          } else {
            this.store.refreshModelsAndQuotas(false);
          }
        }
      });
    }
    return this.autoRevalidate;
  }

  aboutToAppear(): void {
    this.sheetMounted = true;
    const ctrl = this.ensureAutoRevalidate();
    ctrl.update({ scopeKey: `model_picker:${this.effectiveHostId}` });
    ctrl.setVisible(true);
  }

  @Monitor('effectiveHostId')
  onEffectiveHostIdChanged(): void {
    if (!this.sheetMounted || this.autoRevalidate === null) {
      return;
    }
    this.autoRevalidate.update({ scopeKey: `model_picker:${this.effectiveHostId}` });
  }

  aboutToDisappear(): void {
    this.sheetMounted = false;
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
  }

  @Computed
  get isNewSession(): boolean {
    return this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0;
  }

  @Computed
  get detectedProviders(): string[] {
    void this.fleetStore.hostDetailRevision;
    const detail = this.customMode
      ? this.store.getScopedHostDetail(this.effectiveHostId)
      : this.store.currentHostDetail;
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
    return (this.forceShowProviderSwitcher || this.isNewSession) && this.detectedProviders.length > 1;
  }

  @Computed
  get activeCatalog(): ProviderModelCatalogDto | null {
    void this.fleetStore.hostDetailRevision;
    if (this.customMode) {
      return this.store.catalogForHostProvider(this.effectiveHostId, this.effectiveProvider, true);
    }
    return this.store.catalogForProvider(this.effectiveProvider, true);
  }

  @Computed
  get providerModels(): ProviderModelSpecDto[] {
    void this.fleetStore.hostDetailRevision;
    if (this.customMode) {
      return this.store.modelsForHostProvider(
        this.effectiveHostId,
        this.effectiveProvider,
        this.customAgentId,
        true
      );
    }
    return this.store.modelsForProvider(this.effectiveProvider, true);
  }

  @Computed
  get activeModelSpec(): ProviderModelSpecDto | null {
    return resolveActiveModelSpec(
      this.effectiveProvider,
      this.providerModels,
      this.effectiveModel
    );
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
    if (active === null) {
      return '';
    }
    const catalogDefault = this.activeCatalog !== null ? this.activeCatalog.configured_default_effort : null;
    return normalizeEffortSlug(
      resolveLocalSupportedEffort(active, this.effectiveEffort, catalogDefault)
    );
  }

  private liveModelSpec(specId: string, fallback: ProviderModelSpecDto): ProviderModelSpecDto {
    const models = this.providerModels;
    const cleanId = specId.trim().toLowerCase();
    for (let i = 0; i < models.length; i++) {
      if (models[i].id.trim().toLowerCase() === cleanId) {
        return models[i];
      }
    }
    return fallback;
  }

  private isModelSpecSelected(specId: string): boolean {
    const active = this.activeModelSpec;
    return active !== null && active.id.trim().toLowerCase() === specId.trim().toLowerCase();
  }

  private resolvedEffortForModelSpec(spec: ProviderModelSpecDto): string {
    const catalogDefault = this.activeCatalog !== null ? this.activeCatalog.configured_default_effort : null;
    return resolveLocalSupportedEffort(spec, this.effectiveEffort, catalogDefault);
  }

  private isSelectedProvider(provider: string): boolean {
    const provs = this.detectedProviders;
    const current = this.effectiveProvider;
    const active = provs.includes(current)
      ? current
      : (provs.length > 0 ? provs[0] : '');
    return active === provider;
  }

  private resolveModelListMaxHeightVp(): number {
    const winH = this.store.windowHeightVp;
    if (!Number.isFinite(winH) || winH <= 0) {
      return 184;
    }
    return Math.max(112, Math.min(184, Math.floor(winH - 260)));
  }

  build() {
    Column({ space: OrbitTokens.SPACE_XS }) {
      // Top Icon-Only Provider Segmented Switcher
      if (this.showAgentSwitcher) {
        Row() {
          if (this.detectedProviders.length > 5) {
            Scroll() {
              Row({ space: OrbitTokens.SPACE_MICRO }) {
                Repeat<string>(this.detectedProviders)
                  .each((ri: RepeatItem<string>) => {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      OrbitProviderBrandIcon({
                        provider: ri.item,
                        iconSize: 15,
                        fallbackIconColor: this.isSelectedProvider(ri.item)
                          ? ORBIT_COLOR.onAccent
                          : ORBIT_COLOR.iconPrimary
                      })
                        .opacity(this.isSelectedProvider(ri.item) ? 1 : 0.72)
                    }
                    .constraintSize({ minWidth: 38, minHeight: 34 })
                    .padding({
                      left: OrbitTokens.SPACE_SM,
                      right: OrbitTokens.SPACE_SM,
                      top: OrbitTokens.SPACE_XS,
                      bottom: OrbitTokens.SPACE_XS
                    })
                    .borderRadius(8)
                    .backgroundColor(
                      this.isSelectedProvider(ri.item)
                        ? ORBIT_COLOR.accentPrimaryFill
                        : Color.Transparent
                    )
                    .hoverEffect(HoverEffect.Highlight)
                    .accessibilityText(formatProviderLabel(ri.item))
                    .accessibilitySelected(this.isSelectedProvider(ri.item))
                    .onClick((): void => {
                      if (this.customMode) {
                        this.onSelectProvider(ri.item);
                      } else {
                        this.store.switchDraftProvider(ri.item);
                      }
                    })
                  })
                  .key((prov: string): string => `provider_tab_${prov}`)
              }
              .padding(OrbitTokens.SPACE_MICRO)
              .alignItems(VerticalAlign.Center)
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .align(Alignment.Start)
            .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(12) })
            .width('100%')
            .borderRadius(10)
            .backgroundColor(ORBIT_COLOR.recessed)
            .clip(true)
          } else {
            Row({ space: OrbitTokens.SPACE_MICRO }) {
              Repeat<string>(this.detectedProviders)
                .each((ri: RepeatItem<string>) => {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    OrbitProviderBrandIcon({
                      provider: ri.item,
                      iconSize: 15,
                      fallbackIconColor: this.isSelectedProvider(ri.item)
                        ? ORBIT_COLOR.onAccent
                        : ORBIT_COLOR.iconPrimary
                    })
                      .opacity(this.isSelectedProvider(ri.item) ? 1 : 0.72)
                  }
                  .layoutWeight(1)
                  .constraintSize({ minHeight: 34 })
                  .padding({
                    left: OrbitTokens.SPACE_XS,
                    right: OrbitTokens.SPACE_XS,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .borderRadius(8)
                  .backgroundColor(
                    this.isSelectedProvider(ri.item)
                      ? ORBIT_COLOR.accentPrimaryFill
                      : Color.Transparent
                  )
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityText(formatProviderLabel(ri.item))
                  .accessibilitySelected(this.isSelectedProvider(ri.item))
                  .onClick((): void => {
                    if (this.customMode) {
                      this.onSelectProvider(ri.item);
                    } else {
                      this.store.switchDraftProvider(ri.item);
                    }
                  })
                })
                .key((prov: string): string => `provider_tab_${prov}`)
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MICRO)
            .borderRadius(10)
            .backgroundColor(ORBIT_COLOR.recessed)
            .clip(true)
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
      }

      // Provider Header Row
      Row({ space: OrbitTokens.SPACE_XS }) {
        OrbitProviderBrandIcon({ provider: this.effectiveProvider, iconSize: 13 })
        Text(formatProviderLabel(this.effectiveProvider))
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ minWidth: 0 })
          .flexShrink(1)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
      .alignItems(VerticalAlign.Center)

      // Compact Native Model List
      Scroll() {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (this.providerModels.length === 0) {
            Text($r('app.string.settings_agents_no_models'))
              .fontSize(11)
              .fontWeight(FontWeight.Normal)
              .fontColor(ORBIT_COLOR.fgMuted)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .width('100%')
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: OrbitTokens.SPACE_SM,
                bottom: OrbitTokens.SPACE_SM
              })
          } else {
            Repeat<ProviderModelSpecDto>(this.providerModels)
              .each((ri: RepeatItem<ProviderModelSpecDto>) => {
                Button({ type: ButtonType.Normal, stateEffect: false }) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row({ space: OrbitTokens.SPACE_XS }) {
                      Text(formatCleanModelLabel(this.effectiveProvider, this.liveModelSpec(ri.item.id, ri.item).label))
                        .fontSize(13)
                        .fontWeight(this.isModelSpecSelected(ri.item.id) ? FontWeight.Medium : FontWeight.Normal)
                        .fontColor(ORBIT_COLOR.fgPrimary)
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ minWidth: 0 })
                        .flexShrink(1)

                      if (this.resolvedEffortForModelSpec(this.liveModelSpec(ri.item.id, ri.item)).length > 0) {
                        Text(localizedShortEffortResource(this.resolvedEffortForModelSpec(this.liveModelSpec(ri.item.id, ri.item))))
                          .fontSize(11)
                          .fontWeight(FontWeight.Normal)
                          .fontColor(ORBIT_COLOR.fgMuted)
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .maxLines(1)
                          .flexShrink(0)
                      }
                    }
                    .constraintSize({ minWidth: 0 })
                    .layoutWeight(1)
                    .alignItems(VerticalAlign.Center)

                    if (this.isModelSpecSelected(ri.item.id)) {
                      SymbolGlyph($r('sys.symbol.checkmark'))
                        .fontSize(13)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontWeight(FontWeight.Medium)
                        .fontColor([ORBIT_COLOR.accentPrimary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .flexShrink(0)
                    }
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }
                .width('100%')
                .constraintSize({ minHeight: 34 })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: 6,
                  bottom: 6
                })
                .borderRadius(10)
                .attributeModifier(
                  orbitInteractiveRowBg(
                    this.isModelSpecSelected(ri.item.id) ? ORBIT_COLOR.subtleSurface : Color.Transparent,
                    ORBIT_COLOR.headerBtnPressed
                  )
                )
                .hoverEffect(HoverEffect.Highlight)
                .accessibilitySelected(this.isModelSpecSelected(ri.item.id))
                .onClick((): void => {
                  const spec = this.liveModelSpec(ri.item.id, ri.item);
                  if (this.isModelSpecSelected(spec.id)) {
                    this.store.triggerHapticPreset('selection');
                    if (this.customMode) {
                      this.onRequestClose();
                    } else {
                      this.store.showModelPickerSheet = false;
                    }
                    return;
                  }
                  const nextEffort = this.resolvedEffortForModelSpec(spec);
                  if (this.customMode) {
                    this.onSelectModelEffort(
                      this.effectiveProvider,
                      spec.id,
                      nextEffort
                    );
                    if (spec.thinking_options.length === 0) {
                      this.onRequestClose();
                    }
                  } else {
                    this.store.applyProviderModelEffort(
                      this.store.composerProvider,
                      spec.id,
                      nextEffort
                    );
                    if (spec.thinking_options.length === 0) {
                      this.store.showModelPickerSheet = false;
                    }
                  }
                })
              })
              .key((spec: ProviderModelSpecDto): string => `${this.effectiveProvider}_${spec.id}`)
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
      }
      .align(Alignment.TopStart)
      .width('100%')
      .constraintSize({ maxHeight: this.resolveModelListMaxHeightVp() })
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)

      // Pinned Bottom Luminous Thinking Effort Slider
      if (this.availableEfforts.length > 0) {
        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(ORBIT_COLOR.hairline)
          .margin({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_MICRO,
            bottom: OrbitTokens.SPACE_MICRO
          })

        if (this.availableEfforts.length >= 2) {
          Column() {
            OrbitEffortSlider({
              sliderOptions: this.availableEfforts,
              activeEffortSlug: this.activeEffortSlug,
              reducedMotion: this.store.shellStore.reducedMotion,
              onCommitEffort: (effort: string): void => {
                if (this.customMode) {
                  this.onSelectEffort(effort);
                } else {
                  this.store.selectEffort(effort);
                }
              },
              onTriggerHaptic: (preset: OrbitHapticPreset): void => {
                this.store.triggerHapticPreset(preset);
              }
            })
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
        } else {
          Row({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.model_picker_thinking'))
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(ORBIT_COLOR.fgMuted)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .flexShrink(0)
            Blank()
            Text(orbitEffortFullLabelResource(this.availableEfforts[0].effort, this.availableEfforts[0].label))
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(orbitEffortTierVisualSpec(this.availableEfforts[0].effort, 0, 1).fgColor)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .flexShrink(0)
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .alignItems(VerticalAlign.Center)
        }
      }
    }
    .width(Math.min(252, Math.max(220, this.store.windowWidthVp - 48)))
    .padding({
      top: 6,
      bottom: 6
    })
  }
}
