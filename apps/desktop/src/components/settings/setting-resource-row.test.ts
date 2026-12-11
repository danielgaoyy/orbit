import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer, type ViteDevServer } from "vite";

type SettingsPrimitivesModule = typeof import("./settings-primitives.tsx");

let server: ViteDevServer;
let primitives: SettingsPrimitivesModule;

before(async () => {
  server = await createServer({
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
  primitives = (await server.ssrLoadModule(
    "/src/components/settings/settings-primitives.tsx",
  )) as SettingsPrimitivesModule;
});

after(async () => {
  await server?.close();
});

function assertIndependentButtons(html: string) {
  const buttons = [...html.matchAll(/<button\b[^>]*>([\s\S]*?)<\/button>/g)];
  assert.ok(buttons.length >= 1, "expected at least one button");
  for (const [, content] of buttons) {
    assert.doesNotMatch(content, /<button\b/);
  }
}

describe("Settings interactive row hover parity", () => {
  it("applies full-row hover and focus styles to the split-row container instead of the inner button", () => {
    const html = renderToStaticMarkup(
      createElement(primitives.SettingResourceRow, {
        title: "jessdeMacBook-Pro",
        description: "本机",
        status: "v0.15.5",
        onClick: () => undefined,
        action: createElement("button", { type: "button" }, "Sync"),
      }),
    );

    const rowMatch = html.match(/<div[^>]*data-slot="setting-resource-row"[^>]*>/);
    assert.ok(rowMatch, "expected setting-resource-row container");
    assert.match(rowMatch[0], /\bhover:bg-accent\/65\b/);
    assert.match(rowMatch[0], /\bhas-\[(?:>|&gt;)button:focus-visible\]:bg-accent\/65\b/);
    assert.match(rowMatch[0], /\btransition-colors\b/);

    const firstButtonMatch = html.match(/<button\b[^>]*>/);
    assert.ok(firstButtonMatch, "expected clickable row button");
    assert.doesNotMatch(firstButtonMatch[0], /\bhover:bg-/);
    assert.doesNotMatch(firstButtonMatch[0], /\bfocus-visible:bg-/);

    assert.equal(html.match(/<button\b/g)?.length, 2);
    assertIndependentButtons(html);
  });

  it("omits hover background when SettingResourceRow is not clickable", () => {
    const html = renderToStaticMarkup(
      createElement(primitives.SettingResourceRow, {
        title: "Orbit Desktop",
        description: "本机应用",
        status: "v0.15.5",
      }),
    );

    const rowMatch = html.match(/<div[^>]*data-slot="setting-resource-row"[^>]*>/);
    assert.ok(rowMatch, "expected setting-resource-row container");
    assert.doesNotMatch(rowMatch[0], /\bhover:bg-/);
    assert.doesNotMatch(html, /<button\b/);
  });

  it("uses shared raised-card accent hover on SettingDisclosureCard triggers", () => {
    const html = renderToStaticMarkup(
      createElement(primitives.SettingDisclosureCard, {
        title: "Advanced",
        description: "Details",
        children: createElement("div", null, "Body"),
      }),
    );

    const triggerMatch = html.match(/<button\b[^>]*>/);
    assert.ok(triggerMatch, "expected disclosure trigger button");
    assert.match(triggerMatch[0], /\bhover:bg-accent\/65\b/);
    assert.doesNotMatch(triggerMatch[0], /\bhover:bg-surface-recessed\b/);
  });
});
