/**
 * Shared ArkUI V2 attribute modifiers and UI-sync helpers used across common, shell, and list views.
 */

import { UIUtils } from '@kit.ArkUI';

export class OrbitA11yDescriptionModifier implements AttributeModifier<CommonAttribute> {
  private readonly desc: Resource | undefined;

  constructor(desc: Resource | undefined) {
    this.desc = desc;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    if (this.desc !== undefined) {
      instance.accessibilityDescription(this.desc);
    } else {
      instance.accessibilityDescription('');
    }
  }
}

export class OrbitButtonA11yHintModifier implements AttributeModifier<ButtonAttribute> {
  private readonly hint: Resource | undefined;

  constructor(hint: Resource | undefined) {
    this.hint = hint;
  }

  applyNormalAttribute(instance: ButtonAttribute): void {
    if (this.hint !== undefined) {
      instance.accessibilityDescription(this.hint);
    } else {
      instance.accessibilityDescription('');
    }
  }
}

const EMPTY_BUTTON_A11Y_HINT_MODIFIER: OrbitButtonA11yHintModifier =
  new OrbitButtonA11yHintModifier(undefined);
const BUTTON_A11Y_HINT_MODIFIER_CACHE: Map<string, OrbitButtonA11yHintModifier> =
  new Map<string, OrbitButtonA11yHintModifier>();

function buildResourceCacheKey(res: Resource): string {
  const baseKey = `${res.id ?? 0}_${res.bundleName ?? ''}_${res.moduleName ?? ''}`;
  try {
    const serialized = JSON.stringify(res);
    if (serialized.length > 0 && serialized.length <= 256) {
      return serialized;
    }
  } catch (_err) {
    // Fall back to base key if Resource serialization is unavailable.
  }
  return baseKey;
}

export function resolveButtonA11yHintModifier(
  hint: Resource | undefined
): OrbitButtonA11yHintModifier {
  if (hint === undefined) {
    return EMPTY_BUTTON_A11Y_HINT_MODIFIER;
  }
  const key = buildResourceCacheKey(hint);
  const cached = BUTTON_A11Y_HINT_MODIFIER_CACHE.get(key);
  if (cached !== undefined) {
    return cached;
  }
  const mod = new OrbitButtonA11yHintModifier(hint);
  if (BUTTON_A11Y_HINT_MODIFIER_CACHE.size < 96) {
    BUTTON_A11Y_HINT_MODIFIER_CACHE.set(key, mod);
  }
  return mod;
}

export function applySyncUiUpdateSafely(mutate: () => void): void {
  try {
    UIUtils.applySync(mutate);
  } catch (_err) {
    mutate();
  }
}
