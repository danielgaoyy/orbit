import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { after, before, describe, it } from "node:test";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer, type ViteDevServer } from "vite";

type InlineRenameInputModule = typeof import("./inline-rename-input.tsx");

let server: ViteDevServer;
let renameMod: InlineRenameInputModule;

before(async () => {
  server = await createServer({
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
  renameMod = (await server.ssrLoadModule(
    "/src/components/ui/inline-rename-input.tsx",
  )) as InlineRenameInputModule;
});

after(async () => {
  await server?.close();
});

const SRC_ROOT = resolve(import.meta.dirname, "../..");

describe("InlineRenameInput", () => {
  it("uses border-box hairline border without outer ring-1 clipping and matches frame insets", () => {
    const cases = [
      { size: "header" as const, padClass: "px-[7px]", insetPx: 8 },
      { size: "tab" as const, padClass: "px-[4px]", insetPx: 5 },
      { size: "row" as const, padClass: "px-[5px]", insetPx: 6 },
    ];

    for (const c of cases) {
      assert.equal(renameMod.INLINE_RENAME_INSET_PX[c.size], c.insetPx);
      const html = renderToStaticMarkup(
        createElement(renameMod.InlineRenameInput, {
          size: c.size,
          value: "Refactor TopBar",
          onChange: () => {},
        }),
      );
      assert.match(html, /data-slot="inline-rename-input"/);
      assert.match(html, /\bborder\b/);
      assert.match(html, /\bborder-border-strong\b/);
      assert.ok(html.includes(c.padClass), `expected ${c.padClass} in ${c.size} class list`);
      assert.doesNotMatch(
        html,
        /\bring-1\b/,
        `${c.size} preset must never paint an outer ring-1 that clips under overflow-hidden`,
      );
    }
  });

  it("keeps TopBar single-session and tab rename frames aligned at 0px horizontal shift", () => {
    const topBarSrc = readFileSync(resolve(SRC_ROOT, "components/layout/top-bar.tsx"), "utf8");

    // Header compensates for the 8px title/input frame inset so text x-origin stays identical
    assert.match(topBarSrc, /"pl-\[8px\]"/);
    assert.match(topBarSrc, /pl-\[calc\(var\(--orbit-traffic-pad\)-8px\)\]/);
    assert.match(topBarSrc, /"pl-\[40px\]"/);
    assert.match(topBarSrc, /data-slot="topbar-session-switcher"[\s\S]{0,120}\bpl-\[8px\](?=["\s])/);

    // Display title & header rename input share identical 24px frame + 1px transparent/strong border + px-[7px]
    assert.match(
      topBarSrc,
      /data-slot="topbar-title"[\s\S]{0,600}h-\[24px\][\s\S]{0,200}border border-transparent[\s\S]{0,120}px-\[7px\]/,
    );
    assert.match(
      topBarSrc,
      /<InlineRenameInput[\s\S]{0,800}size="header"[\s\S]{0,120}surface="recessed"/,
    );

    // Tab inline rename aligns icon (`pl-2`) + input (`1px ml + 1px border + 4px pad = 6px` = display `gap-1.5`)
    assert.match(
      topBarSrc,
      /data-slot="topbar-session-tab"[\s\S]{0,160}\bpr-1 pl-2\b[\s\S]{0,900}<InlineRenameInput[\s\S]{0,800}size="tab"[\s\S]{0,120}className="ml-\[1px\]"/,
    );
  });

  it("removes trailing ellipsis from topbar.export across all desktop locales", () => {
    for (const locale of ["en.ts", "zh-CN.ts", "ja.ts"]) {
      const src = readFileSync(resolve(SRC_ROOT, `lib/i18n/locales/${locale}`), "utf8");
      const match = src.match(/"topbar\.export":\s*"([^"]+)"/);
      assert.ok(match, `missing topbar.export in ${locale}`);
      assert.ok(
        !match[1].includes("…") && !match[1].includes("..."),
        `topbar.export in ${locale} should not have ellipsis, got ${match[1]}`,
      );
    }
  });
});
