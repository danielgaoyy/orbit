import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { createServer } from "vite";

const encode = (text: string) => new TextEncoder().encode(text);
const decode = (bytes: Uint8Array) => new TextDecoder().decode(bytes);

class Socket {
  static OPEN = 1;
  readyState = Socket.OPEN;
  requests: { agent_id: string; since_seq: number; request_id: string }[] = [];
  send(bytes: Uint8Array) {
    if (!bytes.length) return;
    const msg = JSON.parse(decode(bytes));
    if (msg.op === "subscribe_timeline") this.requests.push(msg);
  }
  close() {}
}

// Only model the cursor. The backend still handles the handshake, RPCs and paging.
class Model {
  last = 0;
  connection() {}
  cursor() { return this.last; }
  receive(json: string) {
    const msg = JSON.parse(json);
    if (msg.op === "agent_rewound") this.last = 0;
    if (msg.op === "timeline_live") {
      this.last = Math.max(this.last, msg.event.seq);
      return msg.event.agent_id;
    }
    if (msg.events) {
      this.last = Math.max(this.last, msg.events.at(-1)?.seq ?? 0);
      return msg.agent?.agent_id ?? msg.agent_id;
    }
  }
}

test("a truncated rewind resumes only the subscribed timeline on the sending host", async (t) => {
  const server = await createServer({
    configFile: false,
    server: { middlewareMode: true, hmr: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
  t.after(() => server.close());
  const { WasmWebBackend } = await server.ssrLoadModule("/src/lib/wasm-web-backend.ts");
  for (const [name, value] of Object.entries({ WebSocket: Socket, window: globalThis })) {
    const original = Object.getOwnPropertyDescriptor(globalThis, name);
    Object.defineProperty(globalThis, name, { configurable: true, value });
    t.after(() => {
      if (original) Object.defineProperty(globalThis, name, original);
      else Reflect.deleteProperty(globalThis, name);
    });
  }
  const backend = new WasmWebBackend({
    WasmHost: Model,
    protocol_version: () => 1,
    WasmNoiseSession: { create_initiator: () => ({
      write_handshake_e: () => new Uint8Array(),
      read_handshake_ee_es() {},
      encrypt_wire_json: encode,
      decrypt_wire_json: decode,
      free() {},
    }) },
  }, {});
  async function connect(host_id: string, host = backend.host({ host_id }, null)) {
    const online = backend.dial(host, new URL("ws://localhost"), false);
    const socket = host.socket;
    t.after(() => socket.onclose());
    const deliver = (msg: unknown) => socket.onmessage({ data: encode(JSON.stringify(msg)).buffer });
    socket.onopen();
    socket.onmessage({ data: new ArrayBuffer(0) });
    deliver({ op: "welcome" });
    await online;
    await setImmediate();
    return { host, deliver, disconnect: socket.onclose, requests: socket.requests as Socket["requests"] };
  }
  const first = await connect("first");
  const second = await connect("second");
  for (const { host, requests, deliver } of [first, second]) {
    host.model.last = 99;
    const open = backend.timeline(host, "a");
    const duplicate = backend.timeline(host, "a");
    await setImmediate();
    assert.equal(requests.length, 1);
    const req = requests.shift()!;
    assert.equal(req.since_seq, 99);
    deliver({ op: "timeline_catchup", request_id: req.request_id, agent_id: "a", events: [] });
    await Promise.all([open, duplicate]);
  }
  const rewind = (agent_id: string, seq: number) => first.deliver({
    op: "agent_rewound", agent: { agent_id, latest_seq: 5 }, events: [{ seq }],
  });
  rewind("a", 1);
  for (const [since, seq] of [[1, 3], [3, 5]]) {
    await setImmediate();
    assert.equal(first.requests.length, 1);
    const req = first.requests.shift()!;
    assert.equal(req.agent_id, "a");
    assert.equal(req.since_seq, since);
    if (since === 1) {
      first.deliver({ op: "timeline_live", event: { agent_id: "a", seq: 8 } });
    }
    first.deliver({
      op: "timeline_catchup", request_id: req.request_id, agent_id: "a",
      events: [{ seq }], has_more: seq < 5,
    });
  }
  await setImmediate();
  rewind("a", 5);
  rewind("unsubscribed", 1);
  await setImmediate();
  assert.equal(first.requests.length, 0);
  assert.equal(second.requests.length, 0);

  rewind("a", 1);
  await setImmediate();
  const page = first.requests.shift()!;
  first.deliver({ op: "timeline_live", event: { agent_id: "a", seq: 8 } });
  first.deliver({
    op: "timeline_catchup", request_id: page.request_id, agent_id: "a",
    events: [{ seq: 3 }], has_more: true,
  });
  await setImmediate();
  first.disconnect();
  const resumed = await connect("first", first.host);
  assert.deepEqual(resumed.requests.map((req) => req.since_seq), [3]);
  const pending = resumed.requests.shift()!;
  resumed.deliver({ op: "agent_deleted", agent_id: "a" });
  resumed.deliver({
    op: "timeline_catchup", request_id: pending.request_id, agent_id: "a",
    events: [{ seq: 4 }], has_more: true,
  });
  await setImmediate();
  assert.equal(resumed.requests.length, 0);
  resumed.disconnect();
  const afterDelete = await connect("first", first.host);
  assert.equal(afterDelete.requests.length, 0);
});
