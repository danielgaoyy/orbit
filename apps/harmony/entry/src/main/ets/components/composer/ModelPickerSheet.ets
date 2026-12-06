import { LengthMetrics } from '@kit.ArkUI';
import {
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  ThinkingOptionSpecDto,
  formatEffortLabel,
  formatProviderLabel,
  formatShortEffortLabel
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';

interface ModelPickerRowModel {
  spec: ProviderModelSpecDto;
  cleanLabel: string;
  effortSlug: string;
  effortLabel: ResourceStr;
  hasEffort: boolean;
  isSelected: boolean;
}

function normalizeEffortSlug(raw: string): string {
  const clean = raw.trim().toLowerCase();
  if (clean === 'extra_high') {
    return 'xhigh';
  }
  return clean;
}

/**
 * Shared localized compact effort label (`effort_short_*`) used by `OmniComposer` and
 * `ModelPickerSheet` so narrow phone widths at 1.45x font scale stay readable across locales.
 */
export function localizedShortEffortResource(
  effort: string,
  fallbackLabel?: string
): ResourceStr {
  const clean = normalizeEffortSlug(effort);
  if (clean === 'off') {
    return $r('app.string.effort_short_off');
  }
  if (clean === 'low') {
    return $r('app.string.effort_short_low');
  }
  if (clean === 'medium') {
    return $r('app.string.effort_short_medium');
  }
  if (clean === 'high') {
    return $r('app.string.effort_short_high');
  }
  if (clean === 'xhigh') {
    return $r('app.string.effort_short_xhigh');
  }
  if (clean === 'max') {
    return $r('app.string.effort_short_max');
  }
  if (clean === 'ultra') {
    return $r('app.string.effort_ultra');
  }
  const source = fallbackLabel !== undefined && fallbackLabel.trim().length > 0
    ? fallbackLabel.trim()
    : effort;
  return formatShortEffortLabel(source);
}

class ModelPickerA11yTextModifier implements AttributeModifier<ButtonAttribute> {
  private readonly label: ResourceStr;

  constructor(label: ResourceStr) {
    this.label = label;
  }

  applyNormalAttribute(instance: ButtonAttribute): void {
    if (typeof this.label === 'string') {
      instance.accessibilityText(this.label);
    } else {
      instance.accessibilityText(this.label);
    }
  }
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

function findMatchingThinkingEffort(
  options: ThinkingOptionSpecDto[],
  candidate: string | null | undefined
): string {
  if (candidate === null || candidate === undefined) {
    return '';
  }
  const clean = normalizeEffortSlug(candidate);
  if (clean.length === 0) {
    return '';
  }
  for (let i = 0; i < options.length; i++) {
    if (normalizeEffortSlug(options[i].effort) === clean) {
      return options[i].effort;
    }
  }
  return '';
}

/**
 * Pure local mirror of Rust `catalog::resolve_supported_effort_for_model`:
 * `desired` -> `spec.default_effort` -> `catalog.configured_default_effort` -> `thinking_options[0]`.
 * Eliminates synchronous N-API FFI + full-catalog JSON parsing inside `ModelPickerSheet.build()`.
 */
function resolveLocalSupportedEffort(
  spec: ProviderModelSpecDto,
  desiredEffort: string,
  catalogDefaultEffort: string | null
): string {
  const options = spec.thinking_options;
  if (options.length === 0) {
    return '';
  }
  const matchedDesired = findMatchingThinkingEffort(options, desiredEffort);
  if (matchedDesired.length > 0) {
    return matchedDesired;
  }
  const matchedSpecDefault = findMatchingThinkingEffort(options, spec.default_effort);
  if (matchedSpecDefault.length > 0) {
    return matchedSpecDefault;
  }
  const matchedCatalogDefault = findMatchingThinkingEffort(options, catalogDefaultEffort);
  if (matchedCatalogDefault.length > 0) {
    return matchedCatalogDefault;
  }
  return options[0].effort;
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
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;

  @Computed
  get isNewSession(): boolean {
    return this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0;
  }

  @Computed
  get detectedProviders(): string[] {
    const _rev = this.fleetStore.hostDetailRevision;
    const detail = _rev >= 0 ? this.store.currentHostDetail : this.store.currentHostDetail;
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
  get activeCatalog(): ProviderModelCatalogDto | null {
    const _rev = this.fleetStore.hostDetailRevision;
    const _hostId = this.fleetStore.selectedHostId;
    if (_rev < 0 && _hostId.length < 0) {
      return null;
    }
    return this.store.catalogForProvider(this.store.composerProvider);
  }

  @Computed
  get providerModels(): ProviderModelSpecDto[] {
    const _rev = this.fleetStore.hostDetailRevision;
    const _hostId = this.fleetStore.selectedHostId;
    if (_rev < 0 && _hostId.length < 0) {
      return [];
    }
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
      const catalogDefault = this.activeCatalog !== null ? this.activeCatalog.configured_default_effort : null;
      return normalizeEffortSlug(
        resolveLocalSupportedEffort(active, this.store.composerEffort, catalogDefault)
      );
    }
    const efforts = this.availableEfforts;
    if (efforts.length === 0) {
      return '';
    }
    return normalizeEffortSlug(efforts[0].effort);
  }

  @Computed
  get modelRows(): ModelPickerRowModel[] {
    const models = this.providerModels;
    const active = this.activeModelSpec;
    const activeId = active !== null ? active.id : this.store.composerModel;
    const catalogDefault = this.activeCatalog !== null ? this.activeCatalog.configured_default_effort : null;
    const desiredActiveEffort = this.store.composerEffort;
    const provider = this.store.composerProvider;
    const out: ModelPickerRowModel[] = [];
    for (let i = 0; i < models.length; i++) {
      const spec = models[i];
      const isSelected = activeId === spec.id;
      const effortSlug = resolveLocalSupportedEffort(
        spec,
        isSelected ? desiredActiveEffort : '',
        catalogDefault
      );
      const hasEffort = effortSlug.length > 0;
      let label = spec.label;
      if (provider === 'claude_code' && label.startsWith('Claude ')) {
        const stripped = label.substring('Claude '.length).trim();
        if (stripped.length > 0) {
          label = stripped;
        }
      }
      out.push({
        spec: spec,
        cleanLabel: label,
        effortSlug: effortSlug,
        effortLabel: hasEffort ? localizedShortEffortResource(effortSlug) : '',
        hasEffort: hasEffort,
        isSelected: isSelected
      });
    }
    return out;
  }

  private isSelectedProvider(provider: string): boolean {
    const provs = this.detectedProviders;
    const active = provs.includes(this.store.composerProvider)
      ? this.store.composerProvider
      : (provs.length > 0 ? provs[0] : '');
    return active === provider;
  }

  private isSelectedEffort(opt: ThinkingOptionSpecDto): boolean {
    return normalizeEffortSlug(opt.effort) === this.activeEffortSlug;
  }

  private localizedEffortResource(effort: string, compact: boolean): ResourceStr {
    if (compact) {
      return localizedShortEffortResource(effort);
    }
    const clean = normalizeEffortSlug(effort);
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
    if (clean === 'xhigh') {
      return $r('app.string.effort_xhigh');
    }
    if (clean === 'max') {
      return $r('app.string.effort_max');
    }
    if (clean === 'ultra') {
      return $r('app.string.effort_ultra');
    }
    return formatEffortLabel(effort);
  }

  private resolveModelListMaxHeightVp(): number {
    const winH = this.store.windowHeightVp;
    if (!Number.isFinite(winH) || winH <= 0) {
      return 240;
    }
    return Math.max(120, Math.min(240, Math.floor(winH - 240)));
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
        normalizeEffortSlug(opts[i].effort) === eff &&
        opts[i].description !== undefined &&
        opts[i].description !== null &&
        opts[i].description!.trim().length > 0
      ) {
        return opts[i].description!.trim();
      }
    }
    return this.store.effortDescriptionText(eff);
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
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
                        iconSize: 18,
                        fallbackIconColor: this.isSelectedProvider(ri.item)
                          ? ORBIT_COLOR.onAccent
                          : ORBIT_COLOR.iconPrimary
                      })
                        .opacity(this.isSelectedProvider(ri.item) ? 1 : 0.72)
                    }
                    .constraintSize({ minWidth: 44, minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({
                      left: OrbitTokens.SPACE_SM,
                      right: OrbitTokens.SPACE_SM,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .borderRadius(10)
                    .backgroundColor(
                      this.isSelectedProvider(ri.item)
                        ? ORBIT_COLOR.accentPrimaryFill
                        : Color.Transparent
                    )
                    .hoverEffect(HoverEffect.Highlight)
                    .accessibilityText(formatProviderLabel(ri.item))
                    .accessibilitySelected(this.isSelectedProvider(ri.item))
                    .onClick((): void => {
                      this.store.switchDraftProvider(ri.item);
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
            .borderRadius(OrbitTokens.RADIUS_MD)
            .backgroundColor(ORBIT_COLOR.recessed)
            .clip(true)
          } else {
            Row({ space: OrbitTokens.SPACE_MICRO }) {
              Repeat<string>(this.detectedProviders)
                .each((ri: RepeatItem<string>) => {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    OrbitProviderBrandIcon({
                      provider: ri.item,
                      iconSize: 18,
                      fallbackIconColor: this.isSelectedProvider(ri.item)
                        ? ORBIT_COLOR.onAccent
                        : ORBIT_COLOR.iconPrimary
                    })
                      .opacity(this.isSelectedProvider(ri.item) ? 1 : 0.72)
                  }
                  .layoutWeight(1)
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({
                    left: OrbitTokens.SPACE_XS,
                    right: OrbitTokens.SPACE_XS,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .borderRadius(10)
                  .backgroundColor(
                    this.isSelectedProvider(ri.item)
                      ? ORBIT_COLOR.accentPrimaryFill
                      : Color.Transparent
                  )
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityText(formatProviderLabel(ri.item))
                  .accessibilitySelected(this.isSelectedProvider(ri.item))
                  .onClick((): void => {
                    this.store.switchDraftProvider(ri.item);
                  })
                })
                .key((prov: string): string => `provider_tab_${prov}`)
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MICRO)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .backgroundColor(ORBIT_COLOR.recessed)
            .clip(true)
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
      }

      // Provider Header Row + Native Refresh Circle Button
      Row({ space: OrbitTokens.SPACE_SM }) {
        OrbitProviderBrandIcon({ provider: this.store.composerProvider, iconSize: 15 })
        Text(formatProviderLabel(this.store.composerProvider))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
        Blank()
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(15)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.iconSecondary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .enabled(this.store.selectedHostId.length > 0)
        .opacity(this.store.selectedHostId.length > 0 ? 1 : 0.4)
        .hoverEffect(this.store.selectedHostId.length > 0 ? HoverEffect.Highlight : HoverEffect.None)
        .accessibilityText($r('app.string.model_picker_refresh_a11y'))
        .onClick((): void => {
          if (this.store.selectedHostId.length === 0) {
            return;
          }
          this.store.refreshModelsAndQuotas(true);
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_XS })
      .alignItems(VerticalAlign.Center)

      // Native Model List
      Scroll() {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          if (this.modelRows.length === 0) {
            Text($r('app.string.settings_agents_no_models'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .width('100%')
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: OrbitTokens.SPACE_MD,
                bottom: OrbitTokens.SPACE_MD
              })
          } else {
            Repeat<ModelPickerRowModel>(this.modelRows)
              .each((ri: RepeatItem<ModelPickerRowModel>) => {
                Button({ type: ButtonType.Normal, stateEffect: true }) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row({ space: OrbitTokens.SPACE_XS }) {
                      Text(ri.item.cleanLabel)
                        .attributeModifier(
                          orbitTextSubhead(
                            ORBIT_COLOR.fgPrimary,
                            ri.item.isSelected ? FontWeight.Medium : FontWeight.Normal
                          )
                        )
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .flexShrink(1)

                      if (ri.item.hasEffort) {
                        Text(ri.item.effortLabel)
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .constraintSize({ minWidth: 22 })
                          .flexShrink(2)
                      }
                    }
                    .layoutWeight(1)
                    .alignItems(VerticalAlign.Center)

                    if (ri.item.isSelected) {
                      SymbolGlyph($r('sys.symbol.checkmark'))
                        .fontSize(15)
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
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .attributeModifier(
                  orbitInteractiveRowBg(
                    ri.item.isSelected ? ORBIT_COLOR.subtleSurface : Color.Transparent,
                    ORBIT_COLOR.headerBtnPressed
                  )
                )
                .hoverEffect(HoverEffect.Highlight)
                .accessibilitySelected(ri.item.isSelected)
                .onClick((): void => {
                  const row = ri.item;
                  if (row.isSelected) {
                    this.store.triggerHapticPreset('selection');
                    this.store.showModelPickerSheet = false;
                    return;
                  }
                  this.store.applyProviderModelEffort(
                    this.store.composerProvider,
                    row.spec.id,
                    row.effortSlug
                  );
                  if (row.spec.thinking_options.length === 0) {
                    this.store.showModelPickerSheet = false;
                  }
                })
              })
              .key((row: ModelPickerRowModel): string => `${this.store.composerProvider}_${row.spec.id}`)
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

      // Pinned Bottom Thinking Segmented Switcher
      if (this.availableEfforts.length > 0) {
        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(ORBIT_COLOR.hairline)
          .margin({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })

        Column({ space: OrbitTokens.SPACE_SM }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.model_picker_thinking'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
              .maxLines(1)
              .flexShrink(0)
            if (typeof this.activeEffortDescription !== 'string' || this.activeEffortDescription.length > 0) {
              Text(this.activeEffortDescription)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .textAlign(TextAlign.End)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
          .alignItems(VerticalAlign.Center)

          if (this.availableEfforts.length >= 5) {
            Scroll() {
              Row({ space: OrbitTokens.SPACE_MICRO }) {
                Repeat<ThinkingOptionSpecDto>(this.availableEfforts)
                  .each((ri: RepeatItem<ThinkingOptionSpecDto>) => {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Text(this.effortSegmentLabel(ri.item))
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(this.isSelectedEffort(ri.item) ? FontWeight.Medium : FontWeight.Normal)
                        .fontColor(
                          this.isSelectedEffort(ri.item)
                            ? ORBIT_COLOR.onAccent
                            : ORBIT_COLOR.fgSecondary
                        )
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .textAlign(TextAlign.Center)
                    }
                    .constraintSize({ minWidth: 56, minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({
                      left: OrbitTokens.SPACE_SM,
                      right: OrbitTokens.SPACE_SM,
                      top: OrbitTokens.SPACE_XS,
                      bottom: OrbitTokens.SPACE_XS
                    })
                    .borderRadius(10)
                    .backgroundColor(
                      this.isSelectedEffort(ri.item)
                        ? ORBIT_COLOR.accentPrimaryFill
                        : Color.Transparent
                    )
                    .hoverEffect(HoverEffect.Highlight)
                    .attributeModifier(new ModelPickerA11yTextModifier(this.effortFullLabel(ri.item)))
                    .accessibilitySelected(this.isSelectedEffort(ri.item))
                    .onClick((): void => {
                      this.store.selectEffort(ri.item.effort);
                    })
                  })
                  .key((opt: ThinkingOptionSpecDto): string => `effort_tab_${opt.effort}`)
              }
              .padding(OrbitTokens.SPACE_MICRO)
              .alignItems(VerticalAlign.Center)
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .align(Alignment.Start)
            .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(12) })
            .width('100%')
            .borderRadius(OrbitTokens.RADIUS_MD)
            .backgroundColor(ORBIT_COLOR.recessed)
            .clip(true)
          } else {
            Row({ space: OrbitTokens.SPACE_MICRO }) {
              Repeat<ThinkingOptionSpecDto>(this.availableEfforts)
                .each((ri: RepeatItem<ThinkingOptionSpecDto>) => {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Text(this.effortSegmentLabel(ri.item))
                      .fontSize(OrbitTokens.FONT_META)
                      .fontWeight(this.isSelectedEffort(ri.item) ? FontWeight.Medium : FontWeight.Normal)
                      .fontColor(
                        this.isSelectedEffort(ri.item)
                          ? ORBIT_COLOR.onAccent
                          : ORBIT_COLOR.fgSecondary
                      )
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .textAlign(TextAlign.Center)
                  }
                  .layoutWeight(1)
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({
                    left: OrbitTokens.SPACE_XS,
                    right: OrbitTokens.SPACE_XS,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .borderRadius(10)
                  .backgroundColor(
                    this.isSelectedEffort(ri.item)
                      ? ORBIT_COLOR.accentPrimaryFill
                      : Color.Transparent
                  )
                  .hoverEffect(HoverEffect.Highlight)
                  .attributeModifier(new ModelPickerA11yTextModifier(this.effortFullLabel(ri.item)))
                  .accessibilitySelected(this.isSelectedEffort(ri.item))
                  .onClick((): void => {
                    this.store.selectEffort(ri.item.effort);
                  })
                })
                .key((opt: ThinkingOptionSpecDto): string => `effort_tab_${opt.effort}`)
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MICRO)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .backgroundColor(ORBIT_COLOR.recessed)
            .clip(true)
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
      }
    }
    .width(Math.min(304, Math.max(256, this.store.windowWidthVp - 32)))
    .padding({
      top: OrbitTokens.SPACE_SM,
      bottom: OrbitTokens.SPACE_SM
    })
  }
}
