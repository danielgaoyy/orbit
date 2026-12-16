import assert from "node:assert/strict";
import test from "node:test";
import { hermesSource, hermesSources } from "./hermes-models.ts";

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
    { value: "openrouter", label: "OpenRouter" },
    { value: "custom:local", label: "custom:local" },
    { value: "custom:work", label: "custom:work" },
  ]);
  assert.equal(hermesSource("legacy-model"), "");
  assert.deepEqual(models.map((model) => model.id), ids);
});
