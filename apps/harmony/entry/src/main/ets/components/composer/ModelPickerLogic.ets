import {
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  ThinkingOptionSpecDto,
  formatEffortLabel,
  modelSupportsFastMode
} from '../../model/OrbitTypes';
import { normalizeEffortSliderSlug } from './OrbitEffortSliderLogic';

export interface AgyModelEffortSplit {
  baseModelId: string;
  inferredEffort: string;
}

export interface LocalModelTriggerSelection {
  modelId: string;
  modelLabel: string;
  effortSlug: string;
  effortLabel: string;
  hasEffort: boolean;
  pillLabel: string;
  supportsFastMode: boolean;
}

const AGY_SUFFIX_EFFORTS: string[] = ['low', 'medium', 'high', 'xhigh', 'max', 'ultra'];

const RETIRED_CORE_MODEL_SLUGS: string[] = [
  'gpt-5.4',
  'gpt-5.3-codex',
  'gpt-5.2-codex',
  'gpt-5.4-mini',
  'gemini-3.1-pro',
  'gemini-3-flash',
  'gemini-2.5-pro',
  'claude-sonnet-4-5',
  'opusplan',
  'opus',
  'sonnet',
  'haiku'
];

/**
 * Pure ArkTS mirror of Rust `catalog::strip_agy_effort_suffix`.
 */
export function stripAgyEffortSuffix(modelId: string): AgyModelEffortSplit {
  const trimmed = modelId.trim();
  if (trimmed.toLowerCase() === 'gpt-oss-120b-medium') {
    return { baseModelId: trimmed, inferredEffort: '' };
  }
  const lastDash = trimmed.lastIndexOf('-');
  if (lastDash > 0 && lastDash < trimmed.length - 1) {
    const base = trimmed.substring(0, lastDash);
    const suffix = trimmed.substring(lastDash + 1).toLowerCase();
    if (AGY_SUFFIX_EFFORTS.includes(suffix)) {
      return { baseModelId: base, inferredEffort: suffix };
    }
  }
  return { baseModelId: trimmed, inferredEffort: '' };
}

/**
 * Strips the redundant `"Claude "` prefix on Claude Code model labels for compact mobile UI.
 */
export function formatCleanModelLabel(provider: string, rawLabel: string): string {
  const trimmed = rawLabel.trim();
  if (provider.trim().toLowerCase() === 'claude_code' && trimmed.startsWith('Claude ')) {
    const stripped = trimmed.substring('Claude '.length).trim();
    if (stripped.length > 0) {
      return stripped;
    }
  }
  return trimmed;
}

function findModelCaseInsensitive(
  models: ProviderModelSpecDto[],
  targetId: string
): ProviderModelSpecDto | null {
  const clean = targetId.trim().toLowerCase();
  if (clean.length === 0) {
    return null;
  }
  for (let i = 0; i < models.length; i++) {
    if (models[i].id.trim().toLowerCase() === clean) {
      return models[i];
    }
  }
  return null;
}

/**
 * Pure ArkTS mirror of Rust `catalog::sanitize_model_slug_for_provider`:
 * preserves any ID explicitly listed in `models`, and filters legacy retired slugs on core
 * providers (`antigravity`, `codex`, `claude_code`) when absent from the catalog.
 */
export function sanitizeModelSlugForProvider(
  provider: string,
  rawModelId: string,
  models: ProviderModelSpecDto[]
): string {
  const clean = rawModelId.trim();
  if (clean.length === 0) {
    return '';
  }
  if (findModelCaseInsensitive(models, clean) !== null) {
    return clean;
  }
  const cleanProvider = provider.trim().toLowerCase();
  const isLegacyCore =
    cleanProvider === 'antigravity' ||
    cleanProvider === 'codex' ||
    cleanProvider === 'claude_code';
  if (isLegacyCore && RETIRED_CORE_MODEL_SLUGS.includes(clean.toLowerCase())) {
    return '';
  }
  return clean;
}

/**
 * Pure ArkTS mirror of Rust `catalog::resolve_active_model_spec` after provider sanitization.
 *
 * Returns `null` when a non-empty custom `rawModelId` does not match any catalog spec so callers
 * never mis-highlight an unrelated default model row.
 */
export function resolveActiveModelSpec(
  provider: string,
  models: ProviderModelSpecDto[],
  rawModelId: string
): ProviderModelSpecDto | null {
  if (models.length === 0) {
    return null;
  }
  const cleanRaw = sanitizeModelSlugForProvider(provider, rawModelId, models);
  if (cleanRaw.length === 0) {
    for (let i = 0; i < models.length; i++) {
      if (models[i].is_default) {
        return models[i];
      }
    }
    return models[0];
  }

  const exact = findModelCaseInsensitive(models, cleanRaw);
  if (exact !== null) {
    return exact;
  }

  const cleanProvider = provider.trim().toLowerCase();
  if (cleanProvider === 'antigravity') {
    const split = stripAgyEffortSuffix(cleanRaw);
    if (split.inferredEffort.length > 0) {
      const byBase = findModelCaseInsensitive(models, split.baseModelId);
      if (byBase !== null) {
        return byBase;
      }
    }
  }

  if (cleanProvider === 'dsh') {
    const lowered = cleanRaw.toLowerCase();
    for (let i = 0; i < models.length; i++) {
      const trimmedId = models[i].id.trim();
      if (!trimmedId.startsWith('[')) {
        continue;
      }
      try {
        const parsed: Object = JSON.parse(trimmedId) as Object;
        if (Array.isArray(parsed)) {
          const tuple = parsed as Object[];
          if (tuple.length === 2 && typeof tuple[0] === 'string' && typeof tuple[1] === 'string') {
            const prov = (tuple[0] as string).toLowerCase();
            const mod = (tuple[1] as string).toLowerCase();
            if (mod === lowered || `${prov}/${mod}` === lowered || `${prov}:${mod}` === lowered) {
              return models[i];
            }
          }
        }
      } catch {
        // Ignore malformed tuple
      }
    }
  }

  if (cleanProvider === 'claude_code') {
    const needle = `-${cleanRaw.toLowerCase()}-`;
    for (let i = 0; i < models.length; i++) {
      if (models[i].id.toLowerCase().includes(needle)) {
        return models[i];
      }
    }
  }

  return null;
}

export function findMatchingThinkingEffort(
  options: ThinkingOptionSpecDto[],
  candidate: string | null | undefined
): string {
  if (candidate === null || candidate === undefined) {
    return '';
  }
  const clean = normalizeEffortSliderSlug(candidate);
  if (clean.length === 0) {
    return '';
  }
  for (let i = 0; i < options.length; i++) {
    if (normalizeEffortSliderSlug(options[i].effort) === clean) {
      return options[i].effort;
    }
  }
  return '';
}

/**
 * Pure local mirror of Rust `catalog::resolve_supported_effort_for_model`:
 * `desired` -> `spec.default_effort` -> `catalog.configured_default_effort` -> `thinking_options[0]`.
 *
 * When `spec === null`, mirrors Rust (`desired || catalogDefault || 'medium'`) unless
 * `fallbackMediumWhenUnmatched` is `false` (used for ACP where models default to no effort).
 */
export function resolveLocalSupportedEffort(
  spec: ProviderModelSpecDto | null,
  desiredEffort: string,
  catalogDefaultEffort: string | null,
  fallbackMediumWhenUnmatched: boolean = true
): string {
  if (spec === null) {
    const cleanDesired = normalizeEffortSliderSlug(desiredEffort);
    if (cleanDesired.length > 0) {
      return cleanDesired;
    }
    const cleanCatalog = catalogDefaultEffort !== null
      ? normalizeEffortSliderSlug(catalogDefaultEffort)
      : '';
    if (cleanCatalog.length > 0) {
      return cleanCatalog;
    }
    return fallbackMediumWhenUnmatched ? 'medium' : '';
  }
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

function resolveEffortDisplayLabel(
  spec: ProviderModelSpecDto | null,
  effortSlug: string
): string {
  const clean = normalizeEffortSliderSlug(effortSlug);
  if (clean.length === 0) {
    return '';
  }
  if (spec !== null) {
    for (let i = 0; i < spec.thinking_options.length; i++) {
      if (normalizeEffortSliderSlug(spec.thinking_options[i].effort) === clean) {
        const label = spec.thinking_options[i].label.trim();
        if (label.length > 0) {
          return label;
        }
      }
    }
  }
  return formatEffortLabel(clean);
}

/**
 * Pure in-memory model trigger snapshot shared by `OmniComposer`, `/btw`, and store display labels.
 * Eliminates synchronous N-API FFI + full-catalog `JSON.parse` during ArkUI `build()`.
 */
export function resolveLocalModelTriggerSelection(
  provider: string,
  models: ProviderModelSpecDto[],
  catalog: ProviderModelCatalogDto | null,
  desiredModel: string,
  desiredEffort: string,
  emptyFallbackLabel: string
): LocalModelTriggerSelection {
  const cleanProvider = provider.trim().toLowerCase();
  const cleanDesired = sanitizeModelSlugForProvider(provider, desiredModel, models);
  const cleanEffort = desiredEffort.trim();
  const configuredDefaultModel = catalog !== null ? catalog.configured_default_model : null;
  const catalogDefaultEffort = catalog !== null ? catalog.configured_default_effort : null;

  const activeSpec = resolveActiveModelSpec(provider, models, cleanDesired);
  const resolvedModelId = activeSpec !== null
    ? activeSpec.id
    : (cleanDesired.length > 0
      ? cleanDesired
      : (configuredDefaultModel !== null ? configuredDefaultModel.trim() : ''));

  let modelLabel = '';
  if (activeSpec !== null && activeSpec.label.trim().length > 0) {
    modelLabel = formatCleanModelLabel(provider, activeSpec.label);
  } else if (resolvedModelId.length > 0) {
    const baseLabel = cleanProvider === 'antigravity'
      ? stripAgyEffortSuffix(resolvedModelId).baseModelId
      : resolvedModelId;
    modelLabel = formatCleanModelLabel(provider, baseLabel);
  } else if (models.length > 0 && models[0].label.trim().length > 0) {
    modelLabel = formatCleanModelLabel(provider, models[0].label);
  } else {
    modelLabel = emptyFallbackLabel;
  }

  let effectiveDesiredEffort = cleanEffort;
  if (effectiveDesiredEffort.length === 0 && cleanProvider === 'antigravity' && cleanDesired.length > 0) {
    effectiveDesiredEffort = stripAgyEffortSuffix(cleanDesired).inferredEffort;
  }

  const effortSlug = resolveLocalSupportedEffort(
    activeSpec,
    effectiveDesiredEffort,
    catalogDefaultEffort,
    cleanProvider !== 'acp'
  );
  const effortLabel = resolveEffortDisplayLabel(activeSpec, effortSlug);
  const hasEffort = effortSlug.length > 0 || effortLabel.length > 0;
  const pillLabel = effortLabel.length > 0 ? `${modelLabel} ${effortLabel}` : modelLabel;
  const supportsFastMode = modelSupportsFastMode(provider, activeSpec);

  return {
    modelId: resolvedModelId,
    modelLabel: modelLabel,
    effortSlug: effortSlug,
    effortLabel: effortLabel,
    hasEffort: hasEffort,
    pillLabel: pillLabel,
    supportsFastMode: supportsFastMode
  };
}
