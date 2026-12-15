import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { describe, it } from "node:test";
import { createXtermStreamController, type XtermStreamState } from "./xterm-subscription.ts";
import { encodeTerminalPaste, pasteForReview, registerPasteTarget } from "./terminal-paste.ts";

describe("createXtermStreamController (native subscription error handling & input gate)", () => {
  for (const mode of ["embedded", "detached"] as const) {
    it(`surfaces native allocation rejection without legacy fallback, blocks input/paste, and recovers on retry (${mode})`, async () => {
      let attempt = 0;
      let legacyCalls = 0;
      const writes: string[] = [];
      const chunks: string[] = [];
      const states: XtermStreamState[] = [];
      const unsubscribed: string[] = [];
      const pasteCleanup = { current: null as (() => void) | null };
      const binaryEmitter = { current: null as ((bytes: Uint8Array) => void) | null };

      const targetId = `term-${mode}`;
      const controller = createXtermStreamController({
        isTauri: true,
        hostId: "host-a",
        terminalId: targetId,
        slot: 1,
        subscribeBinary: async (_hostId, _terminalId, onChunk) => {
          attempt += 1;
          binaryEmitter.current = onChunk;
          if (attempt === 1) {
            throw new Error("no available terminal slot");
          }
          // Deliver initial backlog chunk before promise settles.
          onChunk(new TextEncoder().encode("prompt$ "));
          return `sub-${mode}-2`;
        },
        unsubscribeBinary: (subId) => {
          unsubscribed.push(subId);
        },
        subscribeLegacySlot: () => {
          legacyCalls += 1;
          return () => {};
        },
        onChunk: (bytes) => {
          chunks.push(new TextDecoder().decode(bytes));
        },
        onStateChange: (next) => {
          states.push(next);
          if (next.status === "ready") {
            if (!pasteCleanup.current) {
              pasteCleanup.current = registerPasteTarget("host-a", targetId, {
                modes: { bracketedPasteMode: true },
                async paste(text) {
                  writes.push(encodeTerminalPaste(text, true));
                },
              });
            }
          } else if (pasteCleanup.current) {
            pasteCleanup.current();
            pasteCleanup.current = null;
          }
        },
      });

      const sendData = (data: string) => {
        if (!controller.isReady()) return;
        writes.push(data);
      };

      controller.start();
      await new Promise((resolve) => setTimeout(resolve, 0));

      // Native rejection MUST NOT fall back to legacy slot stream and MUST block input & paste.
      assert.equal(legacyCalls, 0);
      assert.equal(controller.isReady(), false);
      assert.equal(controller.getState().status, "error");
      assert.match(controller.getState().error ?? "", /no available terminal slot/);

      sendData("whoami\r");
      const pasteBlocked = await pasteForReview("host-a", targetId, "echo blocked", () => true, () => true);
      assert.equal(pasteBlocked, false);
      assert.deepEqual(writes, []);

      // Retrying once a slot is available restores output, input, and paste.
      controller.retry();
      await new Promise((resolve) => setTimeout(resolve, 0));

      assert.equal(legacyCalls, 0);
      assert.equal(controller.isReady(), true);
      assert.equal(controller.getState().status, "ready");
      assert.equal(controller.getState().error, null);
      assert.deepEqual(chunks, ["prompt$ "]);

      binaryEmitter.current?.(new TextEncoder().encode("live"));
      assert.deepEqual(chunks, ["prompt$ ", "live"]);

      sendData("ls\r");
      const pasteAllowed = await pasteForReview("host-a", targetId, "echo ok", () => true, () => true);
      assert.equal(pasteAllowed, true);
      assert.deepEqual(writes, ["ls\r", "\x1b[200~echo ok\x1b[201~"]);

      controller.dispose();
      pasteCleanup.current?.();
      assert.deepEqual(unsubscribed, [`sub-${mode}-2`]);
    });
  }

  it("uses legacy slot subscription only in non-Tauri browser runtimes", () => {
    let legacyCalls = 0;
    let legacyDisposed = false;
    let binaryCalls = 0;
    const chunks: string[] = [];

    const controller = createXtermStreamController({
      isTauri: false,
      hostId: "host-web",
      terminalId: "term-web",
      slot: 2,
      subscribeBinary: async () => {
        binaryCalls += 1;
        return "unexpected";
      },
      unsubscribeBinary: () => {},
      subscribeLegacySlot: (_host, _slot, onChunk) => {
        legacyCalls += 1;
        onChunk(new TextEncoder().encode("web-ok"));
        return () => {
          legacyDisposed = true;
        };
      },
      onChunk: (bytes) => chunks.push(new TextDecoder().decode(bytes)),
      onStateChange: () => {},
    });

    controller.start();
    assert.equal(binaryCalls, 0);
    assert.equal(legacyCalls, 1);
    assert.equal(controller.isReady(), true);
    assert.deepEqual(chunks, ["web-ok"]);

    controller.dispose();
    assert.equal(legacyDisposed, true);
  });

  it("wires XtermPane to createXtermStreamController with retry UI and no silent Tauri slot fallback", () => {
    const source = readFileSync(new URL("../components/xterm-pane.tsx", import.meta.url), "utf8");
    assert.match(source, /createXtermStreamController\(/);
    assert.match(source, /data-terminal-subscription-error="true"/);
    assert.match(source, /data-terminal-subscription-retry="true"/);
    assert.match(source, /terminal\.streamUnavailable/);
    assert.match(source, /terminal\.retryConnection/);
    assert.doesNotMatch(source, /subscribeTerminalBinary[\s\S]{0,400}catch[\s\S]{0,200}subscribeTerminalSlot/);
  });
});
