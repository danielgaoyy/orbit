import assert from "node:assert/strict";
import test from "node:test";
import type {
  ProviderAccountSlot,
  ProviderMultiAccountCapability,
} from "../../lib/ipc/types.ts";
import {
  formatHermesModelDisplay,
  formatHermesSourceLabel,
  groupHermesCredentialsByPool,
  hermesSource,
  hermesSources,
  isHermesAccountSlot,
  parseHermesSlotId,
  resolveHermesLoginMethods,
} from "./hermes-models.ts";

test("Hermes groups model IDs by source without rewriting the selection", () => {
  const ids = [
    "openrouter:org/model:free",
    "openrouter:another",
    "custom:local:llama:8b",
    "custom:work:org/model",
    "legacy-model",
  ];
  const models = ids.map((id) => ({ id }));
  assert.deepEqual(hermesSources(models), [
    { value: "openrouter", label: "OpenRouter", shortLabel: "OpenRouter" },
    { value: "custom:local", label: "local", shortLabel: "local" },
    { value: "custom:work", label: "work", shortLabel: "work" },
  ]);
  assert.equal(hermesSource("legacy-model"), "");
  assert.deepEqual(models.map((model) => model.id), ids);
});

test("formatHermesModelDisplay strips verbose provider prefixes while keeping clean source badges", () => {
  assert.deepEqual(
    formatHermesModelDisplay({
      id: "openai-codex:gpt-6.3-astra",
      label: "ChatGPT or Codex Subscription · gpt-6.3-astra",
    }),
    {
      name: "gpt-6.3-astra",
      source: "openai-codex",
      sourceLabel: "ChatGPT · Codex",
      shortSource: "Codex",
    },
  );

  assert.deepEqual(
    formatHermesModelDisplay({
      id: "custom:lumina:claude-opus-5-5",
      label: "claude-opus-5-5",
    }),
    {
      name: "claude-opus-5-5",
      source: "custom:lumina",
      sourceLabel: "lumina",
      shortSource: "lumina",
    },
  );

  assert.deepEqual(
    formatHermesModelDisplay({
      id: "openrouter:anthropic/claude-sonnet-4:free",
      label: "OpenRouter · anthropic/claude-sonnet-4:free",
    }),
    {
      name: "anthropic/claude-sonnet-4:free",
      source: "openrouter",
      sourceLabel: "OpenRouter",
      shortSource: "OpenRouter",
    },
  );

  assert.deepEqual(
    formatHermesModelDisplay({
      id: "openai-codex:gpt-5.4",
      label: "",
    }),
    {
      name: "gpt-5.4",
      source: "openai-codex",
      sourceLabel: "ChatGPT · Codex",
      shortSource: "Codex",
    },
  );

  assert.equal(formatHermesSourceLabel("nous", true), "Nous");
  assert.equal(formatHermesSourceLabel("nous", false), "Nous Portal");
});

test("Hermes account slots parse, filter, and group by pool with priority ordering", () => {
  const mkSlot = (
    overrides: Partial<ProviderAccountSlot> & Pick<ProviderAccountSlot, "slot_id" | "label">,
  ): ProviderAccountSlot => ({
    provider: "acp",
    isolation_kind: "env_dir",
    account_email: null,
    is_system_default: false,
    principal_hash: null,
    is_default: false,
    auth_state: "ready",
    cooldown_until: null,
    created_at: "1970-01-01T00:00:00Z",
    last_used_at: null,
    ...overrides,
  });

  const slots: ProviderAccountSlot[] = [
    mkSlot({
      provider: "codex",
      slot_id: "default",
      label: "Codex Default",
      is_system_default: true,
      is_default: true,
    }),
    mkSlot({
      slot_id: "hermes:openai-codex:43bd2b",
      label: "device_code",
      is_default: false,
      created_at: "1970-01-01T00:00:01Z",
    }),
    mkSlot({
      slot_id: "hermes:openai-codex:01c227",
      label: "hermes-wechat",
      is_default: true,
      created_at: "1970-01-01T00:00:00Z",
    }),
    mkSlot({
      slot_id: "hermes:openrouter:99aa11",
      label: "primary-key",
      isolation_kind: "api_key",
      is_default: true,
    }),
  ];

  assert.equal(isHermesAccountSlot(slots[0]), false);
  assert.equal(isHermesAccountSlot(slots[1]), true);
  assert.deepEqual(parseHermesSlotId("hermes:openai-codex:01c227"), {
    pool: "openai-codex",
    credId: "01c227",
  });
  assert.deepEqual(parseHermesSlotId("hermes:custom:lumina:abc"), {
    pool: "custom:lumina",
    credId: "abc",
  });
  assert.equal(parseHermesSlotId("default"), null);

  const groups = groupHermesCredentialsByPool(slots);
  assert.equal(groups.length, 2);
  assert.equal(groups[0].pool, "openai-codex");
  assert.equal(groups[0].label, "ChatGPT · Codex");
  assert.deepEqual(
    groups[0].credentials.map((c) => c.slot_id),
    ["hermes:openai-codex:01c227", "hermes:openai-codex:43bd2b"],
  );
  assert.equal(groups[1].pool, "openrouter");
  assert.equal(groups[1].credentials[0].slot_id, "hermes:openrouter:99aa11");
});

test("resolveHermesLoginMethods prefers daemon-discovered Hermes methods including Gemini & custom endpoints", () => {
  const caps: ProviderMultiAccountCapability[] = [
    {
      provider: "acp",
      supported: true,
      max_slots: 0,
      isolation_kind: "env_dir",
      reason: null,
      alternatives: [],
      login_methods: [
        {
          id: "google-ai-ultra",
          label: "Google AI Ultra plan",
          isolation_kind: "env_dir",
          accepts_code_input: true,
          requires_plugin: "google",
        },
        {
          id: "xai-oauth",
          label: "xAI Grok OAuth (SuperGrok / Premium+)",
          isolation_kind: "env_dir",
          accepts_code_input: false,
        },
        {
          id: "custom:lumina",
          label: "LUMINA Opus 5.5",
          isolation_kind: "api_key",
          accepts_code_input: true,
          is_custom: true,
        },
        {
          id: "myproxy",
          label: "My Proxy",
          isolation_kind: "api_key",
          accepts_code_input: true,
          is_custom: true,
        },
        {
          id: "gemini",
          label: "Gemini API key",
          isolation_kind: "api_key",
          accepts_code_input: true,
          requires_plugin: "google",
        },
      ],
    },
  ];
  const resolved = resolveHermesLoginMethods(caps);
  assert.equal(resolved.length, 5);
  assert.equal(resolved[0].id, "google-ai-ultra");
  assert.equal(resolved[0].key, false);
  assert.equal(resolved[0].shortName, "Gemini");
  assert.equal(resolved[0].requiresPlugin, "google");
  assert.equal(resolved[1].shortName, "Grok");
  assert.equal(resolved[2].isCustom, true);
  assert.equal(resolved[2].shortName, "lumina");
  assert.equal(resolved[3].isCustom, true);
  assert.equal(resolved[4].id, "gemini");
  assert.equal(resolved[4].key, true);

  assert.equal(
    formatHermesModelDisplay(
      { id: "google-ai-ultra:gemini-4-neon", label: "Google AI Ultra plan · gemini-4-neon" },
      resolved,
    ).shortSource,
    "Gemini",
  );
  assert.equal(formatHermesSourceLabel("custom:lumina", false, resolved), "LUMINA Opus 5.5");
  assert.equal(formatHermesSourceLabel("custom:myproxy", false, resolved), "My Proxy");
});
