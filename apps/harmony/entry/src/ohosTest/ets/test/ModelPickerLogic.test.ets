import { describe, expect, it } from '@ohos/hypium';
import {
  formatCleanModelLabel,
  resolveActiveModelSpec,
  resolveLocalModelTriggerSelection,
  resolveLocalSupportedEffort,
  sanitizeModelSlugForProvider,
  stripAgyEffortSuffix
} from '../../../main/ets/components/composer/ModelPickerLogic';
import {
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  ThinkingOptionSpecDto
} from '../../../main/ets/model/OrbitTypes';

function makeOption(effort: string, label: string, isDefault: boolean = false): ThinkingOptionSpecDto {
  return {
    effort: effort,
    label: label,
    description: null,
    is_default: isDefault
  };
}

function makeModel(
  id: string,
  label: string,
  isDefault: boolean,
  defaultEffort: string | null,
  options: ThinkingOptionSpecDto[],
  supportsFastMode: boolean = false
): ProviderModelSpecDto {
  return {
    id: id,
    label: label,
    description: '',
    is_default: isDefault,
    default_effort: defaultEffort,
    thinking_options: options,
    supports_fast_mode: supportsFastMode
  };
}

export default function modelPickerLogicTest(): void {
  describe('ModelPickerLogic', () => {
    it('strips Antigravity effort suffixes while preserving gpt-oss-120b-medium', 0, () => {
      const splitHigh = stripAgyEffortSuffix('gemini-4-carbon-high');
      expect(splitHigh.baseModelId).assertEqual('gemini-4-carbon');
      expect(splitHigh.inferredEffort).assertEqual('high');

      const splitUltra = stripAgyEffortSuffix('gemini-4-neon-ULTRA');
      expect(splitUltra.baseModelId).assertEqual('gemini-4-neon');
      expect(splitUltra.inferredEffort).assertEqual('ultra');

      const oss = stripAgyEffortSuffix('gpt-oss-120b-medium');
      expect(oss.baseModelId).assertEqual('gpt-oss-120b-medium');
      expect(oss.inferredEffort).assertEqual('');

      const plain = stripAgyEffortSuffix('claude-opus-5-5');
      expect(plain.baseModelId).assertEqual('claude-opus-5-5');
      expect(plain.inferredEffort).assertEqual('');
    });

    it('matches Rust catalog selection semantics for defaults, retired aliases, case, AGY suffix, and custom IDs', 0, () => {
      const claudeModels: ProviderModelSpecDto[] = [
        makeModel('claude-opus-5-5', 'Claude Opus 5.5', true, 'high', [
          makeOption('low', 'Low'),
          makeOption('medium', 'Medium'),
          makeOption('high', 'High', true),
          makeOption('max', 'Max')
        ], true),
        makeModel('claude-sonnet-5-5', 'Claude Sonnet 5.5', false, 'medium', [
          makeOption('low', 'Low'),
          makeOption('medium', 'Medium', true),
          makeOption('high', 'High')
        ], false)
      ];

      // Empty desired model uses catalog's marked `is_default` model (matching Rust catalog::resolve_active_model_spec)
      const defaultSpec = resolveActiveModelSpec('claude_code', claudeModels, '');
      expect(defaultSpec !== null ? defaultSpec.id : '').assertEqual('claude-opus-5-5');

      // Case-insensitive match
      const upper = resolveActiveModelSpec('claude_code', claudeModels, 'CLAUDE-SONNET-5-5');
      expect(upper !== null ? upper.id : '').assertEqual('claude-sonnet-5-5');

      // Retired legacy alias (`sonnet`) absent as an exact ID sanitizes to default (matches Rust tests.rs:234)
      expect(sanitizeModelSlugForProvider('claude_code', 'sonnet', claudeModels)).assertEqual('');
      const retiredAlias = resolveActiveModelSpec('claude_code', claudeModels, 'sonnet');
      expect(retiredAlias !== null ? retiredAlias.id : '').assertEqual('claude-opus-5-5');

      // Explicit catalog model with a legacy ID is preserved
      const explicitAliasModels: ProviderModelSpecDto[] = [
        makeModel('sonnet', 'Sonnet Explicit', false, 'medium', [makeOption('medium', 'Medium', true)])
      ];
      const explicitAlias = resolveActiveModelSpec('claude_code', explicitAliasModels, 'sonnet');
      expect(explicitAlias !== null ? explicitAlias.id : '').assertEqual('sonnet');

      // Unknown custom model returns null so picker rows do not highlight an unrelated default
      const custom = resolveActiveModelSpec('claude_code', claudeModels, 'claude-custom-9');
      expect(custom === null).assertTrue();

      // Antigravity effort-suffixed ID resolves to base spec
      const agyModels: ProviderModelSpecDto[] = [
        makeModel('gemini-4-carbon', 'Gemini 4 Carbon', true, 'medium', [
          makeOption('low', 'Low'),
          makeOption('medium', 'Medium', true),
          makeOption('high', 'High')
        ])
      ];
      const agyMatch = resolveActiveModelSpec('antigravity', agyModels, 'gemini-4-carbon-high');
      expect(agyMatch !== null ? agyMatch.id : '').assertEqual('gemini-4-carbon');

      // DeepSeek Harness JSON [provider, model] tuple resolves by bare model slug
      const dshModels: ProviderModelSpecDto[] = [
        makeModel('["deepseek-spark","DeepSeek-V4.1-Flash-1214"]', 'DeepSeek-V4.1-Flash-1214', true, 'high', [
          makeOption('low', 'Low'),
          makeOption('high', 'High', true)
        ])
      ];
      const dshMatch = resolveActiveModelSpec('dsh', dshModels, 'DeepSeek-V4.1-Flash-1214');
      expect(dshMatch !== null ? dshMatch.id : '').assertEqual('["deepseek-spark","DeepSeek-V4.1-Flash-1214"]');
    });

    it('preserves user effort across compatible models, matches Rust unmatched fallback, and omits effort for ACP', 0, () => {
      const sonnet = makeModel('claude-sonnet-5-5', 'Claude Sonnet 5.5', false, 'medium', [
        makeOption('low', 'Low'),
        makeOption('medium', 'Medium', true),
        makeOption('high', 'High')
      ]);
      const fixedAcp = makeModel('acp-kimi-k2', 'Kimi K2', true, null, []);

      // Preserves High when supported by target model
      expect(resolveLocalSupportedEffort(sonnet, 'high', 'low')).assertEqual('high');
      // Falls back to spec.default_effort when desired effort is unsupported
      expect(resolveLocalSupportedEffort(sonnet, 'ultra', 'low')).assertEqual('medium');
      // Unmatched non-ACP custom model defaults to medium (Rust catalog::resolve_supported_effort_for_model parity)
      expect(resolveLocalSupportedEffort(null, '', null, true)).assertEqual('medium');
      // Fixed / ACP model without thinking options never gets fabricated effort
      expect(resolveLocalSupportedEffort(fixedAcp, 'high', 'medium')).assertEqual('');
      expect(resolveLocalSupportedEffort(null, '', null, false)).assertEqual('');

      const acpCatalog: ProviderModelCatalogDto = {
        provider: 'acp',
        configured_default_model: null,
        configured_default_effort: null,
        models: [fixedAcp]
      };
      const acpTrigger = resolveLocalModelTriggerSelection(
        'acp',
        [fixedAcp],
        acpCatalog,
        'acp-kimi-k2',
        '',
        'ACP Agent'
      );
      expect(acpTrigger.modelLabel).assertEqual('Kimi K2');
      expect(acpTrigger.hasEffort).assertFalse();
      expect(acpTrigger.effortSlug).assertEqual('');
      expect(acpTrigger.supportsFastMode).assertFalse();
    });

    it('formats clean trigger labels, strips suffix on unknown AGY IDs, and infers AGY effort without FFI', 0, () => {
      expect(formatCleanModelLabel('claude_code', 'Claude Opus 5.5')).assertEqual('Opus 5.5');
      expect(formatCleanModelLabel('codex', 'GPT-6.2 Sol')).assertEqual('GPT-6.2 Sol');

      const agyModels: ProviderModelSpecDto[] = [
        makeModel('gemini-4-carbon', 'Gemini 4 Carbon', true, 'medium', [
          makeOption('low', 'Low'),
          makeOption('medium', 'Medium', true),
          makeOption('high', 'High')
        ], true)
      ];
      const agyCatalog: ProviderModelCatalogDto = {
        provider: 'antigravity',
        configured_default_model: null,
        configured_default_effort: null,
        models: agyModels
      };
      const agyTrigger = resolveLocalModelTriggerSelection(
        'antigravity',
        agyModels,
        agyCatalog,
        'gemini-4-carbon-high',
        '',
        'Default'
      );
      expect(agyTrigger.modelId).assertEqual('gemini-4-carbon');
      expect(agyTrigger.modelLabel).assertEqual('Gemini 4 Carbon');
      expect(agyTrigger.effortSlug).assertEqual('high');
      expect(agyTrigger.effortLabel).assertEqual('High');
      expect(agyTrigger.hasEffort).assertTrue();
      // Antigravity unconditionally gates Fast Mode off
      expect(agyTrigger.supportsFastMode).assertFalse();

      // Unknown Antigravity ID strips trailing `-high` suffix from display label while inferring High effort
      const agyCustom = resolveLocalModelTriggerSelection(
        'antigravity',
        agyModels,
        agyCatalog,
        'gemini-custom-9-high',
        '',
        'Default'
      );
      expect(agyCustom.modelLabel).assertEqual('gemini-custom-9');
      expect(agyCustom.effortSlug).assertEqual('high');
    });
  });
}
