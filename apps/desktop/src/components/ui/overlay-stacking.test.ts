import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, describe, it } from "node:test";
import { Children, isValidElement, type ReactNode } from "react";
import { createServer, type ViteDevServer } from "vite";

let server: ViteDevServer;
before(async () => {
  server = await createServer({
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
});
after(async () => {
  await server?.close();
});

function findElements(
  node: ReactNode,
  predicate: (props: Record<string, unknown>) => boolean,
  out: Array<Record<string, unknown>> = [],
): Array<Record<string, unknown>> {
  Children.forEach(node, (child) => {
    if (!isValidElement<Record<string, unknown>>(child)) return;
    if (predicate(child.props)) out.push(child.props);
    if (child.props.children) {
      findElements(child.props.children as ReactNode, predicate, out);
    }
  });
  return out;
}

describe("Desktop overlay stacking isolation & virtual anchored menu contract", () => {
  it("isolates #root stacking context and elevates only portaled InternalBackdrop to z-50", () => {
    const css = readFileSync(new URL("../../index.css", import.meta.url), "utf8");

    assert.match(
      css,
      /#root\s*\{[^}]*\bisolation:\s*isolate\s*;/,
      "expected #root { isolation: isolate; } so z-20/z-30/z-40 panes never escape above Base UI portals",
    );
    assert.match(
      css,
      /\[data-base-ui-portal\]\s+\[role="presentation"\]\[data-base-ui-inert\]\s*\{[^}]*\bz-index:\s*50\s*;[^}]*\bpointer-events:\s*auto\s*;/,
      "expected portaled Base UI InternalBackdrop to stack at z-50 with pointer-events: auto",
    );
    assert.match(
      css,
      /\[data-base-ui-portal\]\s+\[role="presentation"\]\[data-base-ui-inert\]\[inert\]\s*\{[^}]*\bpointer-events:\s*none\s*;/,
      "expected closing/inert InternalBackdrop to disable pointer events",
    );
    assert.doesNotMatch(
      css,
      /(?:^|\n)\s*\[data-base-ui-inert\]\s*\{/,
      "must never target unscoped [data-base-ui-inert] because markOthers() also tags #root",
    );
  });

  it("forwards virtual anchor & positionMethod props through DropdownMenuContent without hooks", async () => {
    const { DropdownMenuContent } = await server.ssrLoadModule("/src/components/ui/overlays.tsx");
    const { createVirtualMenuAnchor } = await server.ssrLoadModule(
      "/src/components/sidebar/sidebar-menus.tsx",
    );

    const anchor = createVirtualMenuAnchor({ left: 120, top: 84, width: 22, height: 22 });
    assert.deepEqual(anchor.getBoundingClientRect(), {
      x: 120,
      y: 84,
      left: 120,
      top: 84,
      right: 142,
      bottom: 106,
      width: 22,
      height: 22,
    });

    const tree = DropdownMenuContent({
      anchor,
      positionMethod: "fixed",
      disableAnchorTracking: true,
      align: "start",
      sideOffset: 4,
      finalFocus: false,
      children: "items",
    });

    const positioners = findElements(
      tree,
      (p) => p.positionMethod === "fixed" && p.disableAnchorTracking === true,
    );
    assert.equal(positioners.length, 1);
    assert.equal(positioners[0].anchor, anchor);
    assert.equal(positioners[0].align, "start");
    assert.equal(positioners[0].sideOffset, 4);
  });

  it("eliminates dummy pointerEvents:none DropdownMenuTrigger cutouts in AnchoredMenu", () => {
    const source = readFileSync(
      new URL("../sidebar/sidebar-menus.tsx", import.meta.url),
      "utf8",
    );
    const anchoredFnMatch = source.match(
      /function AnchoredMenu\([\s\S]*?\n\}\n\nfunction MenuAction/,
    );
    assert.ok(anchoredFnMatch, "expected AnchoredMenu definition in sidebar-menus.tsx");
    assert.doesNotMatch(
      anchoredFnMatch[0],
      /DropdownMenuTrigger/,
      "AnchoredMenu must not mount a dummy DropdownMenuTrigger that punches a cutout hole in InternalBackdrop",
    );
    assert.match(anchoredFnMatch[0], /anchor=\{virtualAnchor\}/);
    assert.match(anchoredFnMatch[0], /positionMethod="fixed"/);
  });

  it("portals ToastViewport and ZoomHud to document.body at z-[70] above modal dialogs and selects", () => {
    const toastSrc = readFileSync(new URL("./toast-viewport.tsx", import.meta.url), "utf8");
    const zoomSrc = readFileSync(new URL("../layout/zoom-hud.tsx", import.meta.url), "utf8");

    assert.match(toastSrc, /createPortal\(toast,\s*document\.body\)/);
    assert.match(toastSrc, /(?:^|\s)z-\[70\](?=\s|")/);
    assert.match(zoomSrc, /createPortal\(hud,\s*document\.body\)/);
    assert.match(zoomSrc, /(?:^|\s)z-\[70\](?=\s|")/);
  });

  it("keeps Select modal by default and shields nested Dialog/ConfirmDialog portals from pointer-events-none hosts", async () => {
    const css = readFileSync(new URL("../../index.css", import.meta.url), "utf8");
    for (const selector of [
      '[data-slot="confirm-dialog"]',
      '[data-slot="dialog-content"]',
      ".orbit-dialog-content",
      ".orbit-dialog-overlay",
    ]) {
      assert.ok(
        css.includes(selector),
        `expected ${selector} in [data-base-ui-portal] pointer-events: auto list`,
      );
    }

    const confirmSrc = readFileSync(new URL("./confirm-dialog.tsx", import.meta.url), "utf8");
    const dialogSrc = readFileSync(new URL("./dialog-tabs.tsx", import.meta.url), "utf8");
    const selectSrc = readFileSync(new URL("./select.tsx", import.meta.url), "utf8");
    assert.match(confirmSrc, /<BaseDialog\.Portal\s+container=\{typeof document !== "undefined" \? document\.body : undefined\}>/);
    assert.match(dialogSrc, /<BaseDialog\.Portal\s+container=\{typeof document !== "undefined" \? document\.body : undefined\}>/);
    assert.match(selectSrc, /\bmodal\s*=\s*true\b/);
    assert.match(selectSrc, /<BaseSelect\.Root<T>[\s\S]*?\bmodal=\{modal\}/);
    assert.doesNotMatch(
      selectSrc,
      /modal=\{false\}/,
      "Select must not hardcode modal={false}, which suppresses Base UI InternalBackdrop",
    );
  });
});
