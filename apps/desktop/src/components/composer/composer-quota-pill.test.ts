import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const sourcePath = path.join(here, "composer-quota-pill.tsx");
const source = fs.readFileSync(sourcePath, "utf8");

test("ComposerQuotaPill mounts AccountLoginDialog strictly outside </Popover>", () => {
  const popoverCloseIdx = source.lastIndexOf("</Popover>");
  const loginDialogIdx = source.lastIndexOf("<AccountLoginDialog");
  assert.ok(
    popoverCloseIdx > 0 && loginDialogIdx > popoverCloseIdx,
    "AccountLoginDialog must mount outside </Popover> so closing the popover cannot abort login",
  );
});

test("ComposerQuotaPill sets global default with new_only migration scope so active sessions are never disrupted", () => {
  assert.ok(
    source.includes('setDefaultAccountSlot(hostId, provider, slot.slot_id, "new_only")'),
    "Composer set-default must pass new_only migration scope",
  );
});

test("ComposerQuotaPill supports per-draft account overrides and active session switching", () => {
  assert.ok(source.includes("setDraftAccountSlot(hostId, provider, slot.slot_id)"));
  assert.ok(source.includes("switchConversationAccount("));
});

test("ComposerQuotaPill guards busy sessions with defer vs interrupt confirmation and pending switch controls", () => {
  assert.ok(source.includes("isAgentBusy"));
  assert.ok(!source.includes("const agentActivity = useOrbitSelector"));
  assert.ok(source.includes('"defer_if_busy"'));
  assert.ok(source.includes('"interrupt_now"'));
  assert.ok(source.includes('"cancel_pending"'));
  assert.ok(source.includes('"no_pending_switch"'));
  assert.ok(source.includes("pending_switch_slot_id"));
});
