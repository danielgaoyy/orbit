import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer, type ViteDevServer } from "vite";
import { isFilePathStepKind, splitMiddleTruncatedPath } from "./middle-truncate-path.ts";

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

describe("middle-truncated file paths and account-switch separator milestones", () => {
  it("splits directory paths so filename and extension stay pinned in the tail", () => {
    assert.deepEqual(
      splitMiddleTruncatedPath(
        "/home/ec2-user/Code/orbit-fix-btw-account-slot/crates/orbit-daemon/src/account_slots.rs",
      ),
      {
        head: "/home/ec2-user/Code/orbit-fix-btw-account-slot/crates/orbit-daemon/src",
        tail: "/account_slots.rs",
      },
    );

    assert.deepEqual(
      splitMiddleTruncatedPath("C:\\Users\\dev\\orbit\\src\\sandbox.rs"),
      {
        head: "C:\\Users\\dev\\orbit\\src",
        tail: "\\sandbox.rs",
      },
    );

    // Very long filename preserves extension and trailing stem in `tail` without overflowing.
    const longPath =
      "apps/harmony/entry/src/main/ets/components/shell/OrbitSessionTelemetryPopover.test.ets";
    const longParts = splitMiddleTruncatedPath(longPath);
    assert.equal(longParts.head + longParts.tail, longPath);
    assert.ok(longParts.tail.endsWith(".test.ets"));
    assert.ok(longParts.tail.length <= 26);

    // Short bare filenames remain unsplit.
    assert.deepEqual(splitMiddleTruncatedPath("README.md"), { head: "README.md", tail: "" });

    assert.equal(isFilePathStepKind("file_read"), true);
    assert.equal(isFilePathStepKind("file_edit"), true);
    assert.equal(isFilePathStepKind("file_create"), true);
    assert.equal(isFilePathStepKind("shell"), false);
    assert.equal(isFilePathStepKind("search"), false);
  });

  it("renders middle-truncated file paths on both external file_read buttons and inline expandable file_edit rows", async () => {
    const { StepItemRow } = await server.ssrLoadModule(
      "/src/components/stage/stage-tool-renderers.tsx",
    );
    const noopHold = (_el: unknown, fn: () => void) => fn();

    const readHtml = renderToStaticMarkup(
      createElement(StepItemRow, {
        item: {
          item_type: "tool_call",
          seq: 1,
          item_id: "t1",
          status: "completed",
          summary_title: "Read file",
          preview_body: "",
          diff_files: [],
          detail: {
            kind: "file_read",
            path: "/home/ec2-user/Code/orbit-fix-btw-account-slot/crates/orbit-daemon/src/account_slots.rs",
            start_line: 1,
            end_line: 80,
          },
        },
        hostId: "local",
        cwd: "/home/ec2-user/Code/orbit",
        holdViewport: noopHold,
      }),
    );
    assert.match(readHtml, /data-slot="middle-truncated-head"[^>]*>\/home\/ec2-user\/Code\/orbit-fix-btw-account-slot\/crates\/orbit-daemon\/src</);
    assert.match(readHtml, /data-slot="middle-truncated-tail"[^>]*>\/account_slots\.rs</);

    const editHtml = renderToStaticMarkup(
      createElement(StepItemRow, {
        item: {
          item_type: "tool_call",
          seq: 2,
          item_id: "t2",
          status: "completed",
          summary_title: "Edit file",
          preview_body: "",
          diff_files: [{ path: "/home/ec2-user/Code/orbit-fix-btw-account-slot/crates/orbit-protocol/src/accounts.rs", additions: 125, deletions: 5, lines: [] }],
          detail: {
            kind: "file_edit",
            path: "/home/ec2-user/Code/orbit-fix-btw-account-slot/crates/orbit-protocol/src/accounts.rs",
            unified_diff: "@@ -1 +1 @@\n-old\n+new",
          },
        },
        hostId: "local",
        cwd: "/home/ec2-user/Code/orbit",
        holdViewport: noopHold,
      }),
    );
    assert.match(editHtml, /data-slot="middle-truncated-head"[^>]*>\/home\/ec2-user\/Code\/orbit-fix-btw-account-slot\/crates\/orbit-protocol\/src</);
    assert.match(editHtml, /data-slot="middle-truncated-tail"[^>]*>\/accounts\.rs</);
  });

  it("parses legacy and clean account-switch notices and renders them using the compaction separator style", async () => {
    const { parseAccountSwitchNotice } = await server.ssrLoadModule(
      "/src/components/stage/stage-helpers.ts",
    );
    const { AccountSwitchMilestoneRow } = await server.ssrLoadModule(
      "/src/components/stage/stage-step-group.tsx",
    );

    assert.deepEqual(
      parseAccountSwitchNotice("─── Switched to Antigravity · diana.bermudez.2804@gmail.com ───"),
      {
        kind: "switched",
        provider: "Antigravity",
        account: "diana.bermudez.2804@gmail.com",
      },
    );
    assert.deepEqual(
      parseAccountSwitchNotice("Switched to Codex · work@company.com"),
      {
        kind: "switched",
        provider: "Codex",
        account: "work@company.com",
      },
    );
    assert.deepEqual(
      parseAccountSwitchNotice("─── Reloaded Claude Code credentials · main@company.com ───"),
      {
        kind: "reloaded",
        provider: "Claude Code",
        account: "main@company.com",
      },
    );
    assert.equal(parseAccountSwitchNotice("API request timed out"), null);

    const parsed = parseAccountSwitchNotice(
      "─── Switched to Antigravity · diana.bermudez.2804@gmail.com ───",
    );
    const html = renderToStaticMarkup(createElement(AccountSwitchMilestoneRow, { parsed }));
    assert.match(html, /role="separator"/);
    assert.match(html, /data-slot="marker"/);
    assert.match(html, /data-variant="separator"/);
    assert.match(html, /data-slot="marker-icon"/);
    assert.match(html, /diana\.bermudez\.2804@gmail\.com/);
    assert.doesNotMatch(html, /───/);
  });
});
