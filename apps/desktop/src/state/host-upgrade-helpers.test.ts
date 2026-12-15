import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  RECONNECT_FAST_POLL_ATTEMPTS,
  RECONNECT_FAST_POLL_MS,
  RECONNECT_SLOW_POLL_MS,
  formatWireAndSshFallbackError,
  pollHostReconnectedVersion,
  reconnectPollDelayMs,
  verifiedHostVersion,
} from "./host-upgrade-helpers.ts";

function compareSemver(a: string, b: string): number {
  const pa = a.split(".").map((x) => Number(x) || 0);
  const pb = b.split(".").map((x) => Number(x) || 0);
  for (let i = 0; i < 3; i += 1) {
    if ((pa[i] ?? 0) !== (pb[i] ?? 0)) return (pa[i] ?? 0) - (pb[i] ?? 0);
  }
  return 0;
}

describe("host-upgrade-helpers", () => {
  it("preserves both wire and SSH errors when fallback fails", () => {
    const combined = formatWireAndSshFallbackError(
      new Error("RPC timed out after 95s"),
      "Connection closed by 13.228.27.154 port 22",
    );
    assert.ok(combined.includes("RPC timed out after 95s"));
    assert.ok(combined.includes("Connection closed by 13.228.27.154 port 22"));
  });

  it("uses fast polling initially and slower polling for extended relay restarts", () => {
    assert.equal(reconnectPollDelayMs(0), RECONNECT_FAST_POLL_MS);
    assert.equal(reconnectPollDelayMs(RECONNECT_FAST_POLL_ATTEMPTS - 1), RECONNECT_FAST_POLL_MS);
    assert.equal(reconnectPollDelayMs(RECONNECT_FAST_POLL_ATTEMPTS), RECONNECT_SLOW_POLL_MS);
  });

  it("waits across relay downtime, nudges reconnect, and settles immediately once upgraded", async () => {
    let polls = 0;
    let reconnectCalls = 0;
    const sleeps: number[] = [];

    const result = await pollHostReconnectedVersion({
      fromVersion: "0.15.7",
      targetVersion: "0.15.10",
      compareSemver,
      triggerReconnect: async () => {
        reconnectCalls += 1;
      },
      readHostSnapshot: async () => {
        polls += 1;
        if (polls < 12) {
          return { online: false, version: "0.15.7" };
        }
        return { online: true, version: "0.15.10" };
      },
      sleep: async (ms) => {
        sleeps.push(ms);
      },
    });

    assert.deepEqual(result, { online: true, version: "0.15.10" });
    assert.equal(polls, 12);
    assert.ok(reconnectCalls >= 4, `expected periodic reconnect nudges, got ${reconnectCalls}`);
    assert.equal(sleeps.length, 11);
    assert.equal(sleeps[0], RECONNECT_FAST_POLL_MS);
    assert.equal(sleeps[RECONNECT_FAST_POLL_ATTEMPTS], RECONNECT_SLOW_POLL_MS);
  });

  it("returns stale online version when remote host did not actually upgrade", async () => {
    const result = await pollHostReconnectedVersion({
      fromVersion: "0.15.7",
      targetVersion: "0.15.10",
      compareSemver,
      triggerReconnect: async () => {},
      readHostSnapshot: async () => ({ online: true, version: "0.15.7" }),
      sleep: async () => {},
      maxAttempts: 4,
    });

    assert.deepEqual(result, { online: true, version: "0.15.7" });
  });
});

it("never verifies a cached, missing, invalid or offline daemon version", async () => {
  let attempt = 0;
  const result = await pollHostReconnectedVersion({
    fromVersion: "1.0.0", targetVersion: "2.0.0", compareSemver, maxAttempts: 2,
    triggerReconnect: async () => {}, sleep: async () => {},
    readHostSnapshot: async () => ++attempt === 1
      ? { online: false, version: "2.0.0" }
      : { online: true, version: null },
  });
  assert.equal(verifiedHostVersion(result, "2.0.0", compareSemver), false);
  assert.equal(verifiedHostVersion({ online: false, version: "3.0.0" }, "2.0.0", compareSemver), false);
  assert.equal(verifiedHostVersion({ online: true, version: "3" }, "2.0.0", compareSemver), false);
});
