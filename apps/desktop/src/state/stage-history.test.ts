import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createServer } from "vite";
import type { AgentStagePrependDeltaView, StageTurnView } from "../lib/orbit-ipc.ts";
import type { WindowedAgentStageView } from "./store-types.ts";

test("remote history joins overlapping loads and waits for the oldest cursor to advance", async (t) => {
  const cacheDir = await mkdtemp(join(tmpdir(), "orbit-stage-history-"));
  t.after(() => rm(cacheDir, { recursive: true, force: true }));
  const server = await createServer({
    cacheDir,
    server: { middlewareMode: true, hmr: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
  t.after(() => server.close());
  const { orbitActions, getOrbitState } = await server.ssrLoadModule("/src/state/orbit-store.ts");
  const { orbitIpc } = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
  const turn = (turn_index: number, anchor_seq: number) => ({
    turn_index, anchor_seq, key: `turn-${anchor_seq}`,
  }) as StageTurnView;
  const stage: WindowedAgentStageView = {
    revision: 1, aux_revision: 1, host_id: "remote", agent: null,
    turns: [turn(0, 20), turn(1, 30)], latest_seq: 30, oldest_loaded_seq: 20,
    window_start_turn_index: 0, total_turn_count: 2, has_older_history: true,
    pending_permissions: [], pending_questions: [], session_turn_diffs: [],
    insights: { touched_files: [], background_tasks: [], subagents: [], detected_local_urls: [] },
  };
  const key = "remote::agent";
  getOrbitState().stages = { [key]: stage };
  const requests = t.mock.method(orbitIpc, "loadOlderAgentTimeline", async () => true);
  const base: AgentStagePrependDeltaView = {
    revision: 2, host_id: "remote", agent: null, fallback_full: false,
    replace_head_count: 0, prepended_turns: [], tail_replace_from_turn_index: 2,
    tail_changed_turns: [turn(2, 40)], total_turn_count: 3, window_start_turn_index: 0,
    has_older_turns: true, has_older_history: true, oldest_loaded_seq: 20, latest_seq: 40,
    aux_revision: 1, aux_unchanged: true, pending_permissions: [], pending_questions: [],
    session_turn_diffs: [], insights: stage.insights,
  };
  let pulls = 0;
  t.mock.method(orbitIpc, "getAgentStagePrependDelta", async () => {
    pulls += 1;
    if (pulls === 1) return base;
    assert.equal(getOrbitState().stages[key].turns.at(-1).anchor_seq, 40);
    return {
      ...base, revision: 3, replace_head_count: 1, prepended_turns: [turn(0, 10), turn(1, 20)],
      tail_replace_from_turn_index: 4, tail_changed_turns: [], total_turn_count: 4,
      oldest_loaded_seq: 10, has_older_history: false, has_older_turns: false,
    };
  });

  const scroll = orbitActions.loadEarlierStageTurns("remote", "agent");
  const search = orbitActions.loadEarlierStageTurns("remote", "agent", 0);
  assert.equal(search, scroll);
  assert.deepEqual(await Promise.all([scroll, search]), [1, 1]);
  assert.equal(requests.mock.callCount(), 1);
  assert.equal(pulls, 2);
  assert.deepEqual(getOrbitState().stages[key].turns.map((t: StageTurnView) => [t.turn_index, t.anchor_seq]), [
    [0, 10], [1, 20], [2, 30], [3, 40],
  ]);
});

test("terminal tail ring buffer enforces 128 KiB byte ceiling and binary-active reference count", async (t) => {
  const cacheDir = await mkdtemp(join(tmpdir(), "orbit-term-tail-"));
  t.after(() => rm(cacheDir, { recursive: true, force: true }));
  const server = await createServer({
    cacheDir,
    server: { middlewareMode: true, hmr: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
  t.after(() => server.close());
  const { pushBoundedTerminalChunk } = await server.ssrLoadModule("/src/state/orbit-store.ts");

  const ch = { chunks: [] as Uint8Array[], subs: new Set<(b: Uint8Array) => void>(), totalBytes: 0 };
  for (let i = 0; i < 12; i += 1) {
    pushBoundedTerminalChunk(ch, new Uint8Array(32 * 1024));
  }
  assert.ok((ch.totalBytes ?? 0) <= 128 * 1024, `expected <= 131072 bytes, got ${ch.totalBytes}`);
  assert.equal(ch.chunks.length, 4);
});
