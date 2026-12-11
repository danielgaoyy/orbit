import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Select as BaseSelect } from "@base-ui/react/select";
import { createServer, type ViteDevServer } from "vite";

type SelectModule = typeof import("./select.tsx");

let server: ViteDevServer;
let selectMod: SelectModule;

before(async () => {
  server = await createServer({
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
  selectMod = (await server.ssrLoadModule("/src/components/ui/select.tsx")) as SelectModule;
});

after(async () => {
  await server?.close();
});

describe("Select option item layout", () => {
  it("renders badge in parentheses next to the title above full-width description and keeps trigger label clean", () => {
    const options = [
      {
        value: "always_collapsed",
        label: "始终折叠",
        description: "所有步骤组默认折叠，仅在出现未恢复错误时展开。",
      },
      {
        value: "expand_active",
        label: "仅展开当前",
        description: "运行中自动展开最新步骤组外层，完成或开始输出正文后自动收起。",
        badge: "默认",
      },
    ] as const;

    const itemHtml = renderToStaticMarkup(
      createElement(
        BaseSelect.Root,
        { value: "expand_active" },
        selectMod.renderSelectOptionItem(options[1]),
      ),
    );

    assert.match(itemHtml, /data-slot="select-item"[^>]*class="[^"]*\bflex-col\b/);
    assert.match(itemHtml, /data-slot="select-item-badge"[^>]*>\(默认\)</);

    const labelIdx = itemHtml.indexOf('data-slot="select-item-label"');
    const badgeIdx = itemHtml.indexOf('data-slot="select-item-badge"');
    const checkIdx = itemHtml.indexOf("<svg");
    const descIdx = itemHtml.indexOf('data-slot="select-item-description"');
    assert.ok(labelIdx !== -1 && badgeIdx !== -1 && checkIdx !== -1 && descIdx !== -1);
    assert.ok(labelIdx < badgeIdx && badgeIdx < checkIdx && checkIdx < descIdx);

    const triggerHtml = renderToStaticMarkup(
      createElement(selectMod.Select, {
        value: "expand_active",
        options,
        onChange: () => undefined,
      }),
    );
    assert.match(triggerHtml, /data-slot="select-trigger"[^>]*>.*仅展开当前/);
    assert.doesNotMatch(triggerHtml, /默认/);
  });

  it("preserves horizontal badge layout without parentheses when description is omitted", () => {
    const html = renderToStaticMarkup(
      createElement(
        BaseSelect.Root,
        { value: 15 },
        selectMod.renderSelectOptionItem({
          value: 15,
          label: "15 px",
          badge: "默认",
        }),
      ),
    );

    assert.match(html, /data-slot="select-item"[^>]*class="[^"]*\bitems-center justify-between\b/);
    assert.doesNotMatch(html, /data-slot="select-item"[^>]*class="[^"]*\bflex-col\b/);
    assert.match(html, /data-slot="select-item-badge"[^>]*>默认</);
    assert.doesNotMatch(html, /data-slot="select-item-description"/);
  });
});
