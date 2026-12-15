import { en } from "../lib/i18n/locales/en.ts";
import { zhCN } from "../lib/i18n/locales/zh-CN.ts";
import { ja } from "../lib/i18n/locales/ja.ts";
import { installerStarted, singleFlightByHost } from "./host-upgrade-helpers.ts";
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
          return { online: false, connectionState: "disconnected", version: "0.15.7" };
        }
        return { online: true, version: "0.15.10" };
      },
      sleep: async (ms) => {
        sleeps.push(ms);
      },
    });

    assert.deepEqual(result, { online: true, version: "0.15.10" });
    assert.equal(polls, 12);
    assert.equal(reconnectCalls, 2); // Initial connect and one retry at 10s.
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

it("shares the real result even for a concurrent failed upgrade", async () => {
  const flights = singleFlightByHost<boolean>();
  let resolve!: (value: boolean) => void;
  const task = new Promise<boolean>(done => { resolve = done; });
  const first = flights.run("host", () => task);
  const fleet = flights.run("host", async () => true);
  assert.equal(first, fleet);
  resolve(false);
  assert.equal(await fleet, false);
  assert.equal(flights.pending.size, 0);
});

it("rejects failed reconnects and unchanged cached versions", async () => {
  const deps = {
    fromVersion: "2.0.0", targetVersion: "2.0.0", compareSemver, maxAttempts: 2,
    sleep: async () => {}, readHostSnapshot: async () => ({ online: true, version: "2.0.0" }),
  };
  await assert.rejects(pollHostReconnectedVersion({ ...deps, triggerReconnect: async () => { throw Error("offline"); } }), /offline/);
  assert.equal((await pollHostReconnectedVersion({ ...deps, triggerReconnect: async () => {} })).online, false);
  for (const version of ["3.0.0-..", "03.0.0", "3.0.0-01", "3.0.0+.", "3.0.0-a_b"]) {
    assert.equal(verifiedHostVersion({ online: true, version }, "2.0.0", compareSemver), false);
  }
});

it("shows localized Windows installer text at the coordinator's 95% done event", () => {
  for (const locale of [en, zhCN, ja]) {
    const status = (progress: number, done: boolean) => installerStarted(done, progress) ? locale["shell.updating"] : "download";
    assert.equal(status(0.8, false), "download");
    assert.equal(status(0.95, true), locale["shell.updating"]);
    assert.equal(status(0.95, false), status(0.8, true));
  }
});

it("rejects cached reconnects but accepts a matching post-dispatch revision without observing downtime", async () => {
  for (const missed of [true, false]) {
    let polls = 0;
    const result = await pollHostReconnectedVersion({
      fromVersion: "2.0.0", fromRevision: 5, targetVersion: "2.0.0", compareSemver,
      triggerReconnect: async () => {}, sleep: async () => {}, maxAttempts: 2,
      readHostSnapshot: async () => {
        polls++;
        return { online: missed || polls > 1, revision: missed ? 4 + polls : 5, version: "2.0.0" };
      },
    });
    assert.equal(result.online, missed);
    assert.equal(polls, 2);
  }
});

it("never preempts slow same-version or newer-version handshakes", async () => {
  for (const connectionState of ["connecting_direct", "connecting_relay", "reconnecting"]) {
    for (const duration of [7000, 25000]) {
      for (const version of ["1.0.0", "1.1.0"]) {
        let now = 0;
        const attempts: number[] = [];
        const result = await pollHostReconnectedVersion({
          fromVersion: "1.0.0", fromRevision: 1, targetVersion: version, compareSemver,
          triggerReconnect: async () => { attempts.push(now); },
          sleep: async ms => { now += ms; },
          readHostSnapshot: async () => now - attempts.at(-1)! >= duration
            ? { online: true, version, revision: 3 }
            : { online: false, connectionState, version: null, revision: 2 },
        });
        assert.deepEqual(attempts, [0]);
        assert.deepEqual(result, { online: true, version });
      }
    }
  }
});
