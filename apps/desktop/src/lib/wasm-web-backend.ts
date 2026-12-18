import type {
  AgentStageView,
  CoreNotification,
  HostCardView,
  HostDetailView,
  OrbitTransportBackend,
  SessionTelemetrySnapshot,
} from "./orbit-ipc";
import { WebProfileStore } from "./web-profile-store";

type Args = Record<string, unknown>;
interface Profile {
  host_id: string;
  hostname: string;
  daemon_pubkey_b64: string;
  pairing_secret: string;
  direct_endpoints: string[];
  relay_url?: string;
  custom_name?: string | null;
  route_mode?: HostCardView["route_mode"];
  custom_direct_endpoint?: string | null;
}
interface Noise {
  write_handshake_e(): Uint8Array;
  read_handshake_ee_es(bytes: Uint8Array): void;
  encrypt_wire_json(json: string): Uint8Array;
  decrypt_wire_json(bytes: Uint8Array): string;
  free(): void;
}
interface HostModel {
  receive(json: string): string | undefined;
  snapshot(): HostDetailView;
  git_review(cwd: string, path?: string): unknown;
  card(): HostCardView;
  stage(id: string): AgentStageView;
  stage_delta(id: string, revision: number, limit?: number): unknown;
  timeline(id: string): unknown;
  events(id: string): unknown[];
  oldest(id: string): number;
  cursor(id: string): number;
  connection(state: string, message?: string): void;
  synced_composer_draft?(scopeKey: string): unknown;
  list_synced_composer_drafts?(): unknown[];
  free(): void;
}
export interface BrowserBindings {
  WasmNoiseSession: { create_initiator(key: string, secret: string): Noise };
  WasmHost: new (profile: Profile, cached: unknown) => HostModel;
  parse_pairing_uri(text: string): Profile;
  project_fleet_sidebar(data: unknown, req: unknown): unknown;
  get_personal_agent_briefing(
    hosts: HostDetailView[],
    primaryRouterHostId?: string | null,
    nowMs?: number | null,
  ): unknown;
  compose_prompt(req: unknown): unknown;
  provider_catalogs(live: unknown): unknown;
  resolve_model_selection(req: unknown, live: unknown): unknown;
  slash_commands(query: string): unknown;
  render_diagram_svg(req: unknown): unknown;
  export_transcript(meta: unknown, events: unknown, opts: unknown): unknown;
  fleet_overview(revision: number, cards: HostCardView[]): unknown;
  bridge_info(): {
    protocol_version: number;
    core_version: string;
    capabilities: string[];
  };
  render_markdown_blocks(text: string, streaming: boolean): unknown;
  protocol_version(): number;
}

type Wire = Args & {
  op: string;
  request_id?: string;
  agent?: { agent_id: string; latest_seq?: number };
  events?: { seq: number }[];
};
type Reply = {
  resolve: (msg: Wire) => void;
  reject: (err: Error) => void;
  timer: number;
};
type SideStreamSink = {
  onEvent: (ev: Record<string, unknown>) => void;
  accumulated: string;
  lastParseAt: number;
};
interface TimelineSubscription {
  resumeFrom?: number;
  loading?: Promise<void>;
}
interface Host {
  profile: Profile;
  model: HostModel;
  subscriptions: Map<string, TimelineSubscription>;
  workspaceFiles: Map<string, string[]>;
  sessionTelemetry: Map<string, SessionTelemetrySnapshot>;
  pending: Map<string, Reply>;
  pendingSideStreams: Map<string, SideStreamSink>;
  socket?: WebSocket;
  noise?: Noise;
  connecting?: Promise<void>;
  saveTimer?: number;
  writes: Promise<void>;
  active: boolean;
}

function routes(p: Profile) {
  const mode = p.route_mode ?? "auto";
  const directList = [
    ...(p.custom_direct_endpoint ? [p.custom_direct_endpoint] : []),
    ...p.direct_endpoints,
  ];
  const entries = [
    ...(mode === "relay_only" ? [] : directList.map((raw) => ({ raw, relay: false }))),
    ...(mode === "direct_only" ? [] : [{ raw: p.relay_url, relay: true }]),
  ];
  return entries.flatMap(({ raw, relay }) => {
    if (!raw) return [];
    try {
      const url = new URL(raw);
      if (
        !["wss:", "ws:"].includes(url.protocol) ||
        url.username ||
        url.password ||
        url.search ||
        url.hash
      )
        return [];
      const base = url.pathname.replace(/\/+$/, "");
      url.pathname = relay
        ? base + "/v1/client/" + encodeURIComponent(p.daemon_pubkey_b64)
        : base.replace(/\/ws(?:\/e2ee)?$/, "") + "/ws/e2ee";
      return [{ url, relay }];
    } catch {
      return [];
    }
  });
}

export class WasmWebBackend implements OrbitTransportBackend {
  private hosts = new Map<string, Host>();
  private handler?: (ev: CoreNotification) => void;
  private revision = 0;
  private readonly clientInstanceId = `web_${crypto.randomUUID().replace(/-/g, "")}`;
  private readonly draftClientSeq = new Map<string, number>();
  private readonly draftTimers = new Map<string, number>();
  private readonly lastSentDrafts = new Map<string, { text: string; configJson: string }>();
  private readonly syncedDraftScopesByHost = new Map<string, Set<string>>();
  private readonly pendingDrafts = new Map<
    string,
    { hostId: string; scopeKey: string; text: string; config: unknown; configJson: string }
  >();

  private constructor(
    private wasm: BrowserBindings,
    private db: WebProfileStore,
  ) {}

  static async open(wasm: BrowserBindings) {
    const db = await WebProfileStore.open();
    const backend = new WasmWebBackend(wasm, db);
    for (const id of await db.hosts()) {
      const p = await db.read<Profile>("profile/" + id).catch(() => null);
      if (!p || p.host_id !== id) continue;
      const snapshot = await db.read("snapshot/" + id).catch(() => null);
      let host: Host;
      try {
        host = backend.host(p, snapshot);
      } catch {
        host = backend.host(p, null);
      }
      backend.hosts.set(id, host);
      if (navigator.onLine) void backend.connect(host).catch(() => undefined);
    }
    return backend;
  }

  get paired(): boolean {
    return this.hosts.size > 0;
  }
  private host(profile: Profile, cached: unknown): Host {
    return {
      profile,
      model: new this.wasm.WasmHost(profile, cached),
      active: true,
      subscriptions: new Map(),
      workspaceFiles: new Map(),
      sessionTelemetry: new Map(),
      pending: new Map(),
      pendingSideStreams: new Map(),
      writes: Promise.resolve(),
    };
  }

  async pair(uri: string) {
    // Publish a replacement only after the pinned peer has authenticated and storage committed.
    const p = this.wasm.parse_pairing_uri(uri.trim());
    const h = this.host(p, null);
    try {
      await this.connect(h);
      await this.db.write("profile/" + p.host_id, p);
    } catch (err) {
      this.retire(h);
      throw err;
    }
    const previous = this.hosts.get(p.host_id);
    if (previous) this.retire(previous);
    this.hosts.set(p.host_id, h);
    this.notify(h);
    return this.hostCard(h);
  }

  private cancelPendingDraft(hostId: string, scopeKey: string) {
    const key = `${hostId}::${scopeKey}`;
    const timer = this.draftTimers.get(key);
    if (timer !== undefined) {
      window.clearTimeout(timer);
      this.draftTimers.delete(key);
    }
    this.pendingDrafts.delete(key);
  }

  private cancelPendingDraftsForHost(hostId: string) {
    const prefix = `${hostId}::`;
    for (const [key, timer] of this.draftTimers.entries()) {
      if (key.startsWith(prefix)) {
        window.clearTimeout(timer);
        this.draftTimers.delete(key);
      }
    }
    for (const key of Array.from(this.pendingDrafts.keys())) {
      if (key.startsWith(prefix)) {
        this.pendingDrafts.delete(key);
      }
    }
    for (const key of Array.from(this.lastSentDrafts.keys())) {
      if (key.startsWith(prefix)) {
        this.lastSentDrafts.delete(key);
      }
    }
  }

  private releaseNoise(h: Host, expected?: Noise) {
    const noise = h.noise;
    if (!noise) return;
    if (expected && noise !== expected) return;
    h.noise = undefined;
    noise.free();
  }

  private hostCard(h: Host): HostCardView {
    const card = h.model.card();
    const customName = h.profile.custom_name ?? card.custom_name;
    const trimmedCustom = customName?.trim() || null;
    return {
      ...card,
      custom_name: trimmedCustom,
      display_name: trimmedCustom ?? card.display_name,
      route_mode: h.profile.route_mode ?? card.route_mode,
      custom_direct_endpoint:
        h.profile.custom_direct_endpoint !== undefined
          ? h.profile.custom_direct_endpoint
          : card.custom_direct_endpoint,
      relay_url: h.profile.relay_url ?? null,
    };
  }

  private hostSnapshot(h: Host): HostDetailView {
    const snap = h.model.snapshot();
    return {
      ...snap,
      host: this.hostCard(h),
    };
  }

  private supportsRichSide(h: Host): boolean {
    return Boolean(
      (h.model.card() as HostCardView & { supports_rich_side_sessions?: boolean })
        .supports_rich_side_sessions,
    );
  }

  private emitSideDelta(sink: SideStreamSink, rid: string, delta: string) {
    sink.accumulated += delta;
    sink.onEvent({ kind: "delta", request_id: rid, text_delta: delta });
    const now = performance.now();
    if (now - sink.lastParseAt >= 85 && sink.accumulated.trim()) {
      sink.lastParseAt = now;
      sink.onEvent({
        kind: "blocks",
        request_id: rid,
        blocks: this.wasm.render_markdown_blocks(sink.accumulated, true),
      });
    }
  }

  private emitSideDone(
    h: Host,
    sink: SideStreamSink,
    rid: string,
    fullText: unknown,
    error: unknown,
    cancelled: boolean,
    usage?: unknown,
  ) {
    h.pendingSideStreams.delete(rid);
    const full = String(fullText ?? "") || sink.accumulated;
    sink.onEvent({
      kind: "done",
      request_id: rid,
      full_text: full,
      error: error ?? null,
      cancelled,
      ...(usage !== undefined ? { usage: usage ?? null } : {}),
      blocks: full.trim() ? this.wasm.render_markdown_blocks(full, false) : [],
    });
  }

  private pickVoiceConfig(reply: Wire) {
    return { config: reply.config, models: reply.models, capabilities: reply.capabilities };
  }

  private pickVoiceTranscript(reply: Wire) {
    return {
      text: String(reply.text ?? ""),
      language: reply.language ?? null,
      duration_ms: Number(reply.duration_ms ?? 0),
      backend_used: reply.backend_used,
      parsed_intent: reply.parsed_intent ?? null,
      approval_safety: reply.approval_safety ?? null,
    };
  }

  private pickTaskRouting(reply: Wire) {
    return {
      policy: reply.policy,
      effective_routes: reply.effective_routes ?? [],
      ready_provider_count: Number(reply.ready_provider_count ?? 0),
      distinct_family_count: Number(reply.distinct_family_count ?? 0),
      recommended_source: reply.recommended_source ?? null,
    };
  }

  private pickAccountSlots(reply: Wire) {
    return {
      slots: reply.slots ?? [],
      capabilities: reply.capabilities ?? [],
      policy: reply.policy,
      active_failovers: reply.active_failovers ?? [],
    };
  }

  private retire(h: Host) {
    this.cancelPendingDraftsForHost(h.profile.host_id);
    h.active = false;
    clearTimeout(h.saveTimer);
    this.releaseNoise(h);
    h.socket?.close();
    h.model.free();
  }

  async subscribe(handler: (ev: CoreNotification) => void) {
    this.handler = handler;
  }

  private notify(h: Host, agent?: string) {
    if (this.hosts.get(h.profile.host_id) !== h) return;
    const revision = ++this.revision;
    const host_id = h.profile.host_id;
    if (agent && agent.startsWith("draft:")) {
      const scope = agent.slice("draft:".length);
      if (scope === "*") {
        const list = (h.model.list_synced_composer_drafts?.() ?? []) as Array<{
          scope_key?: string;
        }>;
        const liveScopes = new Set<string>();
        for (const item of list) {
          if (item.scope_key) {
            liveScopes.add(item.scope_key);
            this.cancelPendingDraft(host_id, item.scope_key);
            this.lastSentDrafts.delete(`${host_id}::${item.scope_key}`);
            this.handler?.({
              kind: "composer_draft_changed",
              revision: ++this.revision,
              host_id,
              scope_key: item.scope_key,
            });
          }
        }
        const prevScopes = this.syncedDraftScopesByHost.get(host_id);
        if (prevScopes) {
          for (const prevScope of prevScopes) {
            if (!liveScopes.has(prevScope)) {
              this.cancelPendingDraft(host_id, prevScope);
              this.lastSentDrafts.delete(`${host_id}::${prevScope}`);
              this.handler?.({
                kind: "composer_draft_changed",
                revision: ++this.revision,
                host_id,
                scope_key: prevScope,
              });
            }
          }
        }
        this.syncedDraftScopesByHost.set(host_id, liveScopes);
      } else if (scope.length > 0) {
        this.cancelPendingDraft(host_id, scope);
        this.lastSentDrafts.delete(`${host_id}::${scope}`);
        const hasDraft = Boolean(h.model.synced_composer_draft?.(scope));
        const known = this.syncedDraftScopesByHost.get(host_id) ?? new Set<string>();
        if (hasDraft) {
          known.add(scope);
        } else {
          known.delete(scope);
        }
        this.syncedDraftScopesByHost.set(host_id, known);
        this.handler?.({
          kind: "composer_draft_changed",
          revision,
          host_id,
          scope_key: scope,
        });
      }
      return;
    }
    if (agent) {
      this.handler?.({
        kind: "timeline_changed",
        revision,
        host_id,
        agent_id: agent,
      });
    } else {
      this.handler?.({ kind: "host_changed", revision, host_id });
      this.handler?.({ kind: "fleet_changed", revision });
      if (h.saveTimer === undefined)
        h.saveTimer = window.setTimeout(() => {
          h.saveTimer = undefined;
          h.writes = h.writes
            .then(() =>
              h.active
                ? this.db.write("snapshot/" + host_id, h.model.snapshot())
                : undefined,
            )
            .catch(() => undefined); // Live views still work with an exhausted browser quota.
        }, 400);
    }
  }

  private connect(h: Host): Promise<void> {
    if (h.connecting) return h.connecting;
    if (h.noise && h.socket?.readyState === WebSocket.OPEN)
      return Promise.resolve();
    h.connecting = (async () => {
      let failure = new Error("No browser WebSocket route in this pairing");
      for (const route of routes(h.profile)) {
        if (!h.active) throw new Error("Host removed");
        try {
          await this.dial(h, route.url, route.relay);
          return;
        } catch (err) {
          failure = err instanceof Error ? err : new Error(String(err));
        }
      }
      if (h.active) {
        h.model.connection("disconnected", failure.message);
        this.notify(h);
      }
      throw failure;
    })().finally(() => {
      h.connecting = undefined;
    });
    return h.connecting;
  }

  private dial(h: Host, url: URL, relay: boolean): Promise<void> {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(url);
      ws.binaryType = "arraybuffer";
      h.socket = ws;
      let phase: "handshake" | "welcome" | "online" = "handshake";
      let noise: Noise | undefined;
      let heartbeat: number | undefined;
      let awaitingPongSince: number | null = null;
      let finished = false;
      const fail = (err: Error) => {
        if (finished) return;
        finished = true;
        clearTimeout(timeout);
        clearInterval(heartbeat);
        const ownedNoise = noise;
        noise = undefined;
        if (ownedNoise) {
          if (h.noise === ownedNoise) {
            this.releaseNoise(h, ownedNoise);
          } else if (h.active) {
            ownedNoise.free();
          }
        }
        if (h.socket === ws) {
          h.socket = undefined;
          for (const req of h.pending.values()) {
            clearTimeout(req.timer);
            req.reject(err);
          }
          h.pending.clear();
          for (const [reqId, sink] of h.pendingSideStreams.entries()) {
            sink.onEvent({
              kind: "done",
              request_id: reqId,
              full_text: sink.accumulated,
              error: err.message,
              cancelled: false,
              blocks: sink.accumulated.trim()
                ? this.wasm.render_markdown_blocks(sink.accumulated, false)
                : [],
            });
          }
          h.pendingSideStreams.clear();
          if (h.active && phase === "online") {
            // A new connection must not wait for a previous socket's rejected RPC.
            for (const [id, sub] of h.subscriptions) {
              if (sub.loading) h.subscriptions.set(id, { resumeFrom: sub.resumeFrom });
            }
            h.model.connection("disconnected", err.message);
            this.notify(h);
          }
        }
        ws.close();
        reject(err);
      };
      const timeout = window.setTimeout(
        () => fail(new Error("Host handshake timed out")),
        9000,
      );
      ws.onclose = ws.onerror = () => fail(new Error("Host connection closed"));
      ws.onopen = () => {
        if (finished || !h.active) return;
        try {
          noise = this.wasm.WasmNoiseSession.create_initiator(
            h.profile.daemon_pubkey_b64,
            h.profile.pairing_secret,
          );
          h.noise = noise;
          ws.send(new Uint8Array(noise.write_handshake_e()));
        } catch (err) {
          fail(new Error(String(err)));
        }
      };
      ws.onmessage = ({ data }) => {
        try {
          if (finished) return;
          if (!h.active || !(data instanceof ArrayBuffer) || !noise || h.noise !== noise)
            throw new Error("Invalid host stream");
          if (phase === "handshake") {
            noise.read_handshake_ee_es(new Uint8Array(data));
            ws.send(
              new Uint8Array(
                noise.encrypt_wire_json(
                  JSON.stringify({
                    op: "hello",
                    client_id: crypto.randomUUID(),
                    client_name: "Orbit Web",
                    protocol_version: this.wasm.protocol_version(),
                    supports_zstd: false,
                  }),
                ),
              ),
            );
            phase = "welcome";
            return;
          }
          const json = noise.decrypt_wire_json(new Uint8Array(data));
          const msg: Wire = JSON.parse(json);
          awaitingPongSince = null;
          if (phase === "welcome" && msg.op !== "welcome")
            throw new Error("Expected authenticated host welcome");
          const loaded = msg.op === "agents_snapshot"
            ? [...h.subscriptions.keys()].filter((id) => h.model.cursor(id) > 0)
            : null;
          const changed = h.model.receive(json);
          // A rewind on another device while offline invalidates the old cursor.
          if (loaded) {
            for (const id of loaded) {
              if (h.model.cursor(id) !== 0) continue;
              h.subscriptions.set(id, {});
              void this.timeline(h, id).catch(() => undefined);
            }
          }
          if (msg.op === "agent_rewound" && msg.agent) {
            const { agent_id, latest_seq } = msg.agent;
            if (h.subscriptions.has(agent_id)) {
              h.subscriptions.set(agent_id, {});
              if (h.model.cursor(agent_id) < (latest_seq ?? 0))
                void this.timeline(h, agent_id).catch(() => undefined);
            }
          }
          if (phase === "welcome") {
            phase = "online";
            h.noise = noise;
            h.model.connection(relay ? "online_relay" : "online_direct");
            clearTimeout(timeout);
            heartbeat = window.setInterval(() => {
              const now = Date.now();
              if (awaitingPongSince !== null && now - awaitingPongSince >= 25_000) {
                fail(new Error("Host heartbeat timed out"));
                return;
              }
              try {
                if (awaitingPongSince === null) awaitingPongSince = now;
                this.send(h, { op: "ping", ts_ms: now });
              } catch {
                fail(new Error("Host disconnected"));
              }
            }, 10000);
            this.refresh(h);
            for (const id of h.subscriptions.keys())
              void this.timeline(h, id).catch(() => undefined);
            resolve();
          }
          if (
            msg.op === "git_status_response" ||
            msg.op === "git_diff_response"
          ) {
            const cwd =
              msg.op === "git_diff_response"
                ? msg.cwd
                : (msg.status as { cwd: string }).cwd;
            this.handler?.({
              kind: "git_changed",
              revision: ++this.revision,
              host_id: h.profile.host_id,
              cwd: String(cwd),
            });
          }
          if (
            msg.op === "provider_subagents_snapshot" ||
            msg.op === "provider_subagent_updated"
          ) {
            const parentAgentId =
              msg.op === "provider_subagents_snapshot"
                ? typeof msg.parent_agent_id === "string"
                  ? msg.parent_agent_id
                  : ""
                : typeof (msg.subagent as { parent_agent_id?: unknown } | undefined)
                      ?.parent_agent_id === "string"
                  ? ((msg.subagent as { parent_agent_id: string }).parent_agent_id)
                  : "";
            if (parentAgentId) {
              this.handler?.({
                kind: "timeline_changed",
                revision: ++this.revision,
                host_id: h.profile.host_id,
                agent_id: parentAgentId,
              });
            }
          }
          if (msg.op === "agent_deleted" && typeof msg.agent_id === "string") {
            h.subscriptions.delete(msg.agent_id);
            h.sessionTelemetry.delete(msg.agent_id);
          }
          if (msg.op === "session_telemetry_updated" && msg.telemetry && typeof msg.telemetry === "object") {
            const tel = msg.telemetry as SessionTelemetrySnapshot;
            if (typeof tel.agent_id === "string") {
              h.sessionTelemetry.set(tel.agent_id, tel);
              this.handler?.({
                kind: "timeline_changed",
                revision: ++this.revision,
                host_id: h.profile.host_id,
                agent_id: tel.agent_id,
              });
            }
          }
          if (changed != null) this.notify(h, changed);
          if (msg.request_id && h.pendingSideStreams.has(msg.request_id)) {
            const rid = msg.request_id;
            const sink = h.pendingSideStreams.get(rid);
            if (sink) {
              if (msg.op === "side_question_event" && msg.event && typeof msg.event === "object") {
                const ev = msg.event as Record<string, unknown>;
                const kind = String(ev.kind ?? "");
                if (kind === "session_meta") {
                  sink.onEvent({
                    kind: "session_meta",
                    request_id: rid,
                    scope_key: msg.scope_key,
                    side_thread_id: msg.side_thread_id,
                    entry_id: msg.entry_id,
                    strategy: ev.strategy,
                    synced_parent_seq: ev.synced_parent_seq ?? 0,
                    parent_latest_seq: ev.parent_latest_seq ?? 0,
                    cache_eligible: Boolean(ev.cache_eligible),
                    effective_provider: ev.effective_provider,
                    effective_acp_agent_id: ev.effective_acp_agent_id ?? null,
                    effective_model: ev.effective_model ?? null,
                    warm_reused: Boolean(ev.warm_reused),
                  });
                } else if (kind === "thinking_delta") {
                  sink.onEvent({ kind: "thinking_delta", request_id: rid, text_delta: String(ev.text_delta ?? "") });
                } else if (kind === "step_started" || kind === "step_updated") {
                  sink.onEvent({ kind, request_id: rid, step: ev.step });
                } else if (kind === "write_blocked") {
                  sink.onEvent({ kind: "write_blocked", request_id: rid, notice: ev.notice });
                } else if (kind === "text_delta") {
                  this.emitSideDelta(sink, rid, String(ev.text_delta ?? ""));
                } else if (kind === "done") {
                  this.emitSideDone(h, sink, rid, ev.full_text, ev.error, Boolean(ev.cancelled), ev.usage);
                }
                return;
              }
              if (msg.op === "side_question_delta") {
                this.emitSideDelta(sink, rid, String(msg.text_delta ?? ""));
                return;
              }
              if (msg.op === "side_question_done") {
                this.emitSideDone(h, sink, rid, msg.full_text, msg.error, false);
                return;
              }
              if (msg.op === "rpc_error") {
                h.pendingSideStreams.delete(rid);
                sink.onEvent({
                  kind: "done",
                  request_id: rid,
                  full_text: sink.accumulated,
                  error: String(msg.message ?? "Side question failed"),
                  cancelled: false,
                  blocks: [],
                });
                return;
              }
            }
          }
          const req = msg.request_id && h.pending.get(msg.request_id);
          if (req && msg.request_id) {
            h.pending.delete(msg.request_id);
            clearTimeout(req.timer);
            if (msg.op === "rpc_error") {
              const code = typeof msg.code === "string" ? msg.code : "";
              const message = String(msg.message ?? "Host RPC error");
              const err = new Error(
                code.startsWith("voice_")
                  ? JSON.stringify({ code, message })
                  : code
                    ? `[${code}] ${message}`
                    : message,
              ) as Error & { code?: string };
              if (code) err.code = code;
              req.reject(err);
            } else req.resolve(msg);
          }
        } catch (err) {
          fail(new Error(String(err)));
        }
      };
    });
  }

  private send(h: Host, wire: Wire) {
    if (!h.noise || h.socket?.readyState !== WebSocket.OPEN)
      throw new Error("Host offline");
    const ct = new Uint8Array(h.noise.encrypt_wire_json(JSON.stringify(wire)));
    try {
      h.socket.send(ct);
    } catch (err) {
      h.socket?.close();
      throw err;
    }
  }
  private async rpc(
    h: Host,
    op: string,
    args: Args = {},
    timeoutMs = 30000,
  ): Promise<Wire> {
    await this.connect(h);
    const request_id = crypto.randomUUID();
    return new Promise((resolve, reject) => {
      const timer = window.setTimeout(() => {
        h.pending.delete(request_id);
        reject(new Error("Host request timed out"));
      }, timeoutMs);
      h.pending.set(request_id, { resolve, reject, timer });
      try {
        this.send(h, { ...args, op, request_id });
      } catch (err) {
        clearTimeout(timer);
        h.pending.delete(request_id);
        reject(err);
      }
    });
  }
  // Native refresh commands enqueue work and notify on response. Cached views remain usable offline.
  private requestRefresh(h: Host, op: string, args: Args = {}) {
    if (!navigator.onLine) return;
    void this.rpc(h, op, args).catch(() => undefined);
  }
  private refresh(h: Host) {
    for (const op of [
      "list_agents",
      "list_workspaces",
      "discover_projects",
      "list_models",
      "list_provider_models",
      "list_acp_agents",
      "list_pending_permissions",
      "list_conditional_timers",
      "list_goal_runs",
    ])
      this.send(h, {
        op,
        ...(op === "list_conditional_timers" ? { include_resolved: true } : {}),
        request_id: crypto.randomUUID(),
      });
  }
  private timeline(h: Host, id: string) {
    const sub = h.subscriptions.get(id) ?? {};
    h.subscriptions.set(id, sub);
    sub.loading ??= this.catchUpTimeline(h, id, sub).finally(() => {
      sub.loading = undefined;
    });
    return sub.loading;
  }
  private async catchUpTimeline(h: Host, id: string, sub: TimelineSubscription) {
    // Live events may already be ahead of the missing pages when we reconnect.
    sub.resumeFrom ??= h.model.cursor(id);
    while (h.subscriptions.get(id) === sub) {
      const since_seq = sub.resumeFrom;
      const reply = await this.rpc(h, "subscribe_timeline", {
        agent_id: id,
        since_seq,
        tail_limit: since_seq ? null : 300,
      });
      if (reply.has_more !== true) {
        sub.resumeFrom = undefined;
        return;
      }
      const next = reply.events?.at(-1)?.seq;
      if (next == null || next <= since_seq) return;
      sub.resumeFrom = next;
    }
  }

  async invoke<T>(
    command: string,
    args: import("@tauri-apps/api/core").InvokeArgs = {},
  ): Promise<T> {
    if (
      ArrayBuffer.isView(args) ||
      args instanceof ArrayBuffer ||
      Array.isArray(args)
    )
      throw new Error("Binary native IPC is unavailable in Orbit Web");
    return (await this.dispatch(command, args)) as T;
  }

  private async dispatch(cmd: string, a: Args): Promise<unknown> {
    const hosts = [...this.hosts.values()];
    const req = a.req as Args | undefined;
    const id = String(a.hostId ?? req?.host_id ?? "");
    const agent = String(a.agentId ?? "");
    const target = this.hosts.get(id);
    switch (cmd) {
      case "get_bridge_info":
        return this.wasm.bridge_info();
      case "get_app_version":
        return this.wasm.bridge_info().core_version;
      case "parse_markdown_preview":
        return this.wasm.render_markdown_blocks(
          String(a.markdown ?? ""),
          Boolean(a.streaming),
        );
      case "get_fleet_overview":
        return this.wasm.fleet_overview(
          this.revision,
          hosts.map((h) => this.hostCard(h)),
        );
      case "get_fleet_sidebar":
        return this.wasm.project_fleet_sidebar(
          {
            revision: this.revision,
            hosts: hosts.map((h) => this.hostSnapshot(h)),
          },
          req,
        );
      case "get_personal_agent_briefing":
        return this.wasm.get_personal_agent_briefing(
          hosts.map((h) => this.hostSnapshot(h)),
          a.primaryRouterHostId == null ? null : String(a.primaryRouterHostId),
          Date.now(),
        );
      case "pair_host":
        return this.pair(String(a.pairingUri));
      case "get_host_detail":
        return target ? this.hostSnapshot(target) : null;
      case "connect_all_hosts":
      case "on_network_changed":
      case "on_app_foreground":
        return Promise.allSettled(hosts.map((h) => this.connect(h)));
      case "set_account_default_mode": {
        const mode = a.mode as string | undefined;
        const updatedAtMs = typeof a.updatedAtMs === "number" ? a.updatedAtMs : 0;
        if (!mode || mode === "plan") return;
        await Promise.allSettled(
          hosts.map((host) =>
            this.rpc(host, "set_account_default_mode", {
              mode,
              updated_at_ms: updatedAtMs,
            }).catch(() => {}),
          ),
        );
        return;
      }
      case "on_app_background":
        return;
      case "get_fallback_provider_catalogs":
        return this.wasm.provider_catalogs([]);
      case "resolve_model_selection":
        return this.wasm.resolve_model_selection(
          req,
          this.hosts.get(String(req?.host_id))?.model.snapshot()
            .provider_catalogs ?? [],
        );
      case "get_slash_commands":
        return this.wasm.slash_commands(String(a.query ?? ""));
      case "compose_prompt":
        return this.wasm.compose_prompt(req);
      case "render_diagram":
        return this.wasm.render_diagram_svg(req);
      case "list_external_editors":
      case "list_ssh_hosts":
        return [];
      case "get_local_machine_info":
      case "get_cloud_sync_status":
        return null;
    }
    if (!target)
      throw new Error(
        id ? "Unknown paired host" : "This action is unavailable in Orbit Web",
      );
    const h = target;
    switch (cmd) {
      case "connect_host":
        return this.connect(h);
      case "update_host_config": {
        let profileChanged = false;
        let routeChanged = false;
        if ("customName" in a) {
          const nextName =
            typeof a.customName === "string" && a.customName.trim().length > 0
              ? a.customName.trim()
              : null;
          if (h.profile.custom_name !== nextName) {
            h.profile.custom_name = nextName;
            profileChanged = true;
          }
        }
        if ("routeMode" in a && typeof a.routeMode === "string") {
          const nextMode = a.routeMode as HostCardView["route_mode"];
          if (h.profile.route_mode !== nextMode) {
            h.profile.route_mode = nextMode;
            profileChanged = true;
            routeChanged = true;
          }
        }
        if ("customDirectEndpoint" in a) {
          const nextEp =
            typeof a.customDirectEndpoint === "string" && a.customDirectEndpoint.trim().length > 0
              ? a.customDirectEndpoint.trim()
              : null;
          if (h.profile.custom_direct_endpoint !== nextEp) {
            h.profile.custom_direct_endpoint = nextEp;
            profileChanged = true;
            routeChanged = true;
          }
        }
        if ("relayUrl" in a) {
          const nextRelay =
            typeof a.relayUrl === "string" && a.relayUrl.trim().length > 0
              ? a.relayUrl.trim()
              : undefined;
          if (h.profile.relay_url !== nextRelay) {
            h.profile.relay_url = nextRelay;
            profileChanged = true;
            routeChanged = true;
          }
        }
        if (profileChanged) {
          h.writes = h.writes.then(() =>
            h.active ? this.db.write("profile/" + h.profile.host_id, h.profile) : undefined,
          );
          await h.writes;
          if (!h.active) throw new Error("Host removed");
        }
        if (a.reconnect || routeChanged) {
          if (routeChanged && h.socket) {
            h.socket.close();
          }
          await this.connect(h);
          if (!h.active) throw new Error("Host removed");
        }
        if (profileChanged) {
          this.notify(h);
        }
        return this.hostCard(h);
      }
      case "refresh_host":
        await this.connect(h);
        return this.refresh(h);
      case "remove_host":
        this.retire(h);
        this.hosts.delete(id);
        await h.writes;
        await this.db.remove(id);
        this.handler?.({ kind: "fleet_changed", revision: ++this.revision });
        return;
      case "open_agent_timeline":
        return this.timeline(h, agent);
      case "get_workspace_files": {
        const cwd = String(a.cwd);
        const cached = h.workspaceFiles.get(cwd);
        if ((cached && !a.force) || !navigator.onLine) return cached ?? [];
        try {
          const reply = await this.rpc(h, "list_workspace_files", {cwd});
          const files = reply.files as string[];
          h.workspaceFiles.set(cwd, files);
          return files;
        } catch { return cached ?? []; }
      }
      case "search_workspace_symbols": {
        const reply = await this.rpc(h,cmd,{cwd:a.cwd,query:a.query,limit:a.limit});
        return {host_id:id,cwd:reply.cwd,symbols:reply.symbols,truncated:reply.truncated};
      }
      case "fetch_git_status":
        return this.requestRefresh(h, "get_git_status", { cwd: a.cwd });
      case "fetch_git_diff":
        return this.requestRefresh(h, "get_git_diff", {
          cwd: a.cwd,
          path: a.path,
          staged: a.staged ?? false,
        });
      case "get_git_review":
        return h.model.git_review(
          String(a.cwd),
          a.path == null ? undefined : String(a.path),
        );
      case "get_agent_stage":
        return h.model.stage(agent);
      case "get_agent_stage_turns_slice":
        return h.model
          .stage(agent)
          .turns.slice(
            Number(a.startTurnIndex),
            Number(a.startTurnIndex) + Number(a.count),
          );
      case "get_agent_stage_delta":
        return h.model.stage_delta(
          agent,
          Number(a.sinceRevision),
          a.tailTurnLimit == null ? undefined : Number(a.tailTurnLimit),
        );
      case "get_agent_timeline":
        return h.model.timeline(agent);
      case "load_older_agent_timeline": {
        const before_seq = h.model.oldest(agent);
        if (!before_seq) return false;
        await this.rpc(h, "fetch_timeline_before", {
          agent_id: agent,
          before_seq,
          limit: a.limitEvents,
        });
        return true;
      }
      case "export_agent_transcript": {
        const card = h.model
          .snapshot()
          .agents.find((x) => x.agent_id === agent);
        return this.wasm.export_transcript(
          {
            host_id: id,
            agent_id: agent,
            title: card?.title ?? agent,
            provider: card?.provider,
            cwd: card?.cwd,
          },
          h.model.events(agent),
          a.options ?? {},
        );
      }
      case "refresh_quotas":
        return this.requestRefresh(h, "refresh_quotas");
      case "refresh_provider_models":
        return this.requestRefresh(h, "list_provider_models", {
          force_refresh: a.forceRefresh,
        });
      case "refresh_provider_models_now": {
        const reply = await this.rpc(h, "list_provider_models", {
          force_refresh: a.forceRefresh ?? true,
        }, 45000);
        return reply.catalogs ?? [];
      }
      case "mark_agent_seen":
      case "mark_agent_read":
        return this.rpc(h, "mark_agent_read", {
          agent_id: agent,
          ...(a.seq != null ? { seen_seq: a.seq } : {}),
        });
      case "list_directory":
        return this.rpc(h, cmd, { path: a.path });
      case "mark_agent_unread":
      case "interrupt_agent":
      case "interrupt_agent_and_continue":
      case "set_agent_pinned":
      case "set_session_mode":
      case "set_agent_config":
      case "set_agent_model":
      case "switch_agent_provider":
      case "update_agent":
      case "resolve_permission":
      case "answer_question":
      case "send_prompt":
      case "create_agent":
      case "enqueue_prompt":
      case "remove_queued_prompt":
      case "flush_queued_prompt_now":
      case "reorder_queued_prompts":
      case "archive_workspace_v2":
      case "unarchive_workspace":
      case "rename_workspace":
      case "merge_workspaces": {
        const fields: Args = {};
        for (const [key, value] of Object.entries(a)) {
          if (key !== "hostId" && value != null)
            fields[key.replace(/[A-Z]/g, (c) => "_" + c.toLowerCase())] = value;
        }
        if (cmd === "create_agent") {
          fields.worktree = !!a.worktreeBranch;
          if (typeof a.worktreeBranch === "string" && a.worktreeBranch.trim().length > 0) {
            fields.branch = a.worktreeBranch;
          }
          if (typeof a.accountSlotId === "string" && a.accountSlotId.trim().length > 0) {
            const existingLabels =
              fields.labels && typeof fields.labels === "object"
                ? (fields.labels as Record<string, string>)
                : {};
            fields.labels = {
              ...existingLabels,
              "orbit.account_slot_id": a.accountSlotId.trim(),
            };
          }
          delete fields.account_slot_id;
        }
        if (cmd === "enqueue_prompt") fields.queue_id ??= crypto.randomUUID();
        if (cmd === "interrupt_agent_and_continue") fields.preserve_queue = true;
        const wireOp =
          cmd === "interrupt_agent" || cmd === "interrupt_agent_and_continue"
            ? "interrupt_turn"
            : cmd === "archive_workspace_v2"
              ? "archive_workspace"
              : cmd;
        const reply = await this.rpc(h, wireOp, fields);
        if (cmd === "create_agent") return reply.agent?.agent_id;
        if (cmd === "enqueue_prompt") return fields.queue_id;
        return;
      }
      case "get_synced_composer_draft": {
        const scopeKey = String(a.scopeKey ?? "").trim();
        if (!scopeKey) return null;
        return h.model.synced_composer_draft?.(scopeKey) ?? null;
      }
      case "list_synced_composer_drafts": {
        return h.model.list_synced_composer_drafts?.() ?? [];
      }
      case "sync_composer_draft": {
        const card = h.model.card();
        const scopeKey = String(a.scopeKey ?? "").trim();
        if (!scopeKey || scopeKey.startsWith("opt_")) return;
        const key = `${h.profile.host_id}::${scopeKey}`;
        if (!card.composer_draft_sync_supported || !h.noise || h.socket?.readyState !== WebSocket.OPEN) {
          this.cancelPendingDraft(h.profile.host_id, scopeKey);
          return;
        }
        const text = String(a.text ?? "");
        const config = a.config ?? null;
        const configJson = JSON.stringify(config);
        const prevSent = this.lastSentDrafts.get(key);
        if (prevSent && prevSent.text === text && prevSent.configJson === configJson) {
          this.cancelPendingDraft(h.profile.host_id, scopeKey);
          return;
        }
        const configChanged = prevSent?.configJson !== configJson;
        const immediate = Boolean(a.immediate) || text.length === 0 || configChanged;
        this.pendingDrafts.set(key, {
          hostId: h.profile.host_id,
          scopeKey,
          text,
          config,
          configJson,
        });
        const flush = () => {
          const timer = this.draftTimers.get(key);
          if (timer !== undefined) {
            window.clearTimeout(timer);
            this.draftTimers.delete(key);
          }
          const pending = this.pendingDrafts.get(key);
          if (!pending) return;
          this.pendingDrafts.delete(key);
          const target = this.hosts.get(pending.hostId);
          if (!target || !target.noise || target.socket?.readyState !== WebSocket.OPEN) return;
          const seq = (this.draftClientSeq.get(key) ?? 0) + 1;
          this.draftClientSeq.set(key, seq);
          this.lastSentDrafts.set(key, { text: pending.text, configJson: pending.configJson });
          try {
            this.send(target, {
              op: "sync_composer_draft",
              scope_key: pending.scopeKey,
              text: pending.text,
              ...(pending.config != null ? { config: pending.config } : {}),
              client_id: this.clientInstanceId,
              client_seq: seq,
              updated_at_ms: Date.now(),
            });
          } catch {
            // Fire-and-forget live draft sync never disrupts local editing.
          }
        };
        if (immediate) {
          flush();
        } else if (!this.draftTimers.has(key)) {
          const delayMs = text.length > 4096 ? 250 : 80;
          this.draftTimers.set(key, window.setTimeout(flush, delayMs));
        }
        return;
      }
      // --- M3 Security, Audit Chain, Diagnostics, Context Compaction & IDE Migration ---
      case "get_sandbox_config":
        return (await this.rpc(h, cmd)).sandbox_policy ?? null;
      case "update_sandbox_config":
        return (await this.rpc(h, cmd, { sandbox_policy: a.sandboxPolicy ?? null })).sandbox_policy ?? null;
      case "get_audit_chain_status":
        return (await this.rpc(h, cmd)).verification;
      case "export_audit_chain": {
        const reply = await this.rpc(h, cmd, { after_seq: Number(a.afterSeq ?? 0) });
        return { jsonl: String(reply.jsonl ?? ""), next_after_seq: reply.next_after_seq ?? null };
      }
      case "export_diagnostic_bundle":
        return (await this.rpc(h, cmd)).bundle ?? {};
      case "compact_agent_context":
        await this.rpc(h, cmd, { agent_id: agent }, 60000);
        return;
      case "inspect_external_ide_migration":
      case "execute_external_ide_migration": {
        const reply = await this.rpc(
          h,
          cmd,
          { from: a.source ?? null, cwd: a.cwd ?? null, conflict: a.conflict ?? "skip" },
          cmd === "execute_external_ide_migration" ? 45000 : 30000,
        );
        return reply.items ?? [];
      }
      // --- M4 Project Memory ---
      case "list_project_memories":
        return (await this.rpc(h, cmd, {
          cwd: String(a.cwd ?? ""), status: a.status ?? null, category: a.category ?? null,
          query: a.query ?? null, limit: a.limit ?? null,
        })).items ?? [];
      case "upsert_project_memory": {
        const r = (a.req ?? {}) as Args;
        return (await this.rpc(h, cmd, {
          cwd: String(r.cwd ?? ""), id: r.id ?? null, title: String(r.title ?? ""),
          content: String(r.content ?? ""), category: r.category, status: r.status ?? null,
          file_paths: r.file_paths ?? [], tags: r.tags ?? [],
        })).item;
      }
      case "confirm_project_memory":
        return (await this.rpc(h, cmd, { cwd: String(a.cwd ?? ""), id: String(a.memoryId ?? "") })).item;
      case "delete_project_memory":
        return Boolean((await this.rpc(h, cmd, { cwd: String(a.cwd ?? ""), id: String(a.memoryId ?? "") })).deleted);
      case "recall_project_memory":
        return (await this.rpc(h, "recall_project_memories", {
          cwd: String(a.cwd ?? ""), query: String(a.query ?? ""),
          limit: a.limit ?? null, include_unconfirmed: a.includeUnconfirmed ?? null,
        })).hits ?? [];
      // --- M5 WASM Plugins ---
      case "list_plugins":
        return (await this.rpc(h, cmd)).plugins ?? [];
      case "install_plugin":
        return (await this.rpc(h, cmd, { source: String(a.sourcePath ?? ""), enable: Boolean(a.enable) }, 120000)).plugin;
      case "set_plugin_enabled":
        await this.rpc(h, cmd, { plugin_id: String(a.pluginId ?? ""), enabled: Boolean(a.enabled) });
        return;
      case "uninstall_plugin":
        await this.rpc(h, cmd, { plugin_id: String(a.pluginId ?? "") });
        return;
      case "invoke_plugin_op":
        return (await this.rpc(h, cmd, {
          plugin_id: String(a.pluginId ?? ""), operation: String(a.op ?? ""),
          cwd: a.cwd ?? null, input: a.argsJson ?? {},
        })).result;
      case "render_plugin_ui":
        return (await this.rpc(h, cmd, {
          plugin_id: String(a.pluginId ?? ""), slot: a.slot, cwd: a.cwd ?? null,
          action_id: a.actionId ?? null, payload: a.payload ?? null,
        })).spec;
      // --- M6 Voice Control Plane ---
      case "get_voice_config":
        return this.pickVoiceConfig(await this.rpc(h, cmd));
      case "update_voice_config":
        return this.pickVoiceConfig(await this.rpc(h, cmd, { config: a.config }));
      case "download_voice_model":
        return this.pickVoiceConfig(await this.rpc(h, cmd, { model_id: String(a.modelId ?? "") }, 660000));
      case "delete_voice_model":
        return this.pickVoiceConfig(await this.rpc(h, cmd, { model_id: String(a.modelId ?? "") }));
      case "transcribe_voice_audio":
        return this.pickVoiceTranscript(await this.rpc(h, cmd, {
          pcm16_le_base64: String(a.pcm16LeBase64 ?? ""),
          sample_rate_hz: Number(a.sampleRateHz ?? 16000),
          language: a.language ?? null, agent_id: a.agentId ?? null,
        }, 270000));
      case "parse_voice_transcript":
        return this.pickVoiceTranscript(await this.rpc(h, cmd, {
          text: String(a.text ?? ""), language: a.language ?? null, agent_id: a.agentId ?? null,
        }));
      case "approve_voice_permission":
        return (await this.rpc(h, cmd, {
          agent_id: agent, permission_request_id: String(a.permissionRequestId ?? ""),
          confirmed: Boolean(a.confirmed),
        })).safety;
      case "synthesize_voice_speech": {
        const reply = await this.rpc(h, cmd, {
          text: String(a.text ?? ""), language: a.language ?? null, voice_id: a.voiceId ?? null,
        }, 270000);
        return {
          audio_wav_base64: String(reply.audio_wav_base64 ?? ""),
          mime_type: String(reply.mime_type ?? "audio/wav"),
          duration_ms: Number(reply.duration_ms ?? 0),
          backend_used: reply.backend_used,
        };
      }
      case "get_fim_config":
        return (await this.rpc(h, cmd, {}, 10000)).config;
      case "update_fim_config":
        return (await this.rpc(h, cmd, { config: a.config }, 10000)).config;
      case "predict_inline_edit": {
        const input = (a.input ?? {}) as Record<string, unknown>;
        const reply = await this.rpc(h, cmd, {
          cwd: String(input.cwd ?? ""), file_path: String(input.file_path ?? ""),
          language: input.language ?? null, prefix: String(input.prefix ?? ""),
          suffix: String(input.suffix ?? ""), cursor_line: Number(input.cursor_line ?? 1),
          cursor_col: Number(input.cursor_col ?? 0),
        }, 7000);
        return {
          request_id: String(reply.request_id ?? ""), completion: String(reply.completion ?? ""),
          latency_ms: Number(reply.latency_ms ?? 0), source: String(reply.source ?? "off"),
        };
      }
      case "run_pr_patrol":
        return (await this.rpc(h, cmd, {
          cwd: String(a.cwd ?? ""), base_ref: a.baseRef ?? null, head_ref: a.headRef ?? null,
          pr_number: a.prNumber ?? null, post_github_comments: Boolean(a.postGithubComments),
        }, 130000)).report;
      case "start_goal_run":
        return (await this.rpc(h, cmd, {
          agent_id: agent, objective: String(a.objective ?? ""), criteria: a.criteria ?? [],
          verify_command: a.verifyCommand ?? null, max_iterations: a.maxIterations ?? null,
          max_duration_secs: a.maxDurationSecs ?? null, replace_existing: Boolean(a.replaceExisting),
          dispatch_initial_prompt: a.dispatchInitialPrompt === undefined ? null : a.dispatchInitialPrompt,
        })).goal;
      case "update_goal_run":
        return (await this.rpc(h, cmd, {
          goal_id: String(a.goalId ?? ""), objective: a.objective ?? null,
          criteria: a.criteria ?? null, verify_command: a.verifyCommand === undefined ? null : a.verifyCommand,
          max_iterations: a.maxIterations ?? null, max_duration_secs: a.maxDurationSecs ?? null,
        })).goal;
      case "list_goal_runs":
        return (await this.rpc(h, cmd, { agent_id: a.agentId ?? null })).goals ?? [];
      case "control_goal_run":
        return (await this.rpc(h, cmd, { goal_id: String(a.goalId ?? ""), action: a.action })).goal;
      case "reset_workspace_board":
        await this.rpc(h, cmd, {
          workspace_id: String(a.workspaceId ?? ""), new_goal: a.newGoal ?? null, keep_notes: a.keepNotes ?? null,
        });
        return;
      case "resolve_workspace_conflict":
        await this.rpc(h, cmd, {
          workspace_id: String(a.workspaceId ?? ""),
          file_path: a.filePath ?? null,
          resolution: a.resolution ?? null,
          resolved_by: "human",
        });
        return;
      case "harvest_conversation":
        await this.rpc(h, cmd, {
          agent_id: agent, summary_note: a.summaryNote ?? null,
          append_to_workspace_board: Boolean(a.appendToWorkspaceBoard),
        });
        return;
      case "get_usage_insights": {
        const days = Math.min(90, Math.max(1, Math.floor(Number(a.days ?? 7)) || 7));
        return (await this.rpc(h, cmd, { days }, 15000)).snapshot;
      }
      case "get_task_routing_policy":
        return this.pickTaskRouting(await this.rpc(h, cmd, {}, 15000));
      case "update_task_routing_policy":
        return this.pickTaskRouting(await this.rpc(h, cmd, { policy: a.policy }, 15000));
      case "refresh_recommended_task_routing":
        return this.pickTaskRouting(await this.rpc(h, cmd, {
          source_url: a.sourceUrl ?? null,
          reset_custom_overrides: Boolean(a.resetCustomOverrides),
        }, 30000));
      case "refresh_acp_agents":
        await this.rpc(h, "list_acp_agents", {}, 15000);
        return;
      case "list_cli_harnesses":
        return (await this.rpc(h, cmd, {
          include_acp: Boolean(a.includeAcp),
        }, 25000)).harnesses ?? [];
      case "update_cli_harnesses":
        return (await this.rpc(h, cmd, {
          harness_ids: Array.isArray(a.harnessIds) ? a.harnessIds : [],
          include_acp: Boolean(a.includeAcp),
          refresh_models: a.refreshModels ?? true,
        }, 600000)).report;
      case "resolve_task_route":
        return (await this.rpc(h, cmd, {
          prompt: String(a.prompt ?? ""), explicit_role: a.explicitRole ?? null,
          workspace_cwd: a.workspaceCwd ?? null, parent_provider: a.parentProvider ?? null,
          parent_model: a.parentModel ?? null, parent_account_slot_id: a.parentAccountSlotId ?? null,
        }, 15000)).decision;
      case "list_account_slots":
        return this.pickAccountSlots(await this.rpc(h, cmd, {}, 15000));
      case "create_account_slot": {
        const reply = await this.rpc(h, cmd, {
          provider: String(a.provider ?? "codex"), label: String(a.label ?? ""),
          isolation_kind: a.isolationKind ?? null,
        }, 15000);
        return {
          slot: reply.slot, login_command: reply.login_command ?? null,
          login_hint: String(reply.login_hint ?? ""),
        };
      }
      case "delete_account_slot":
        return this.pickAccountSlots(await this.rpc(h, cmd, {
          provider: String(a.provider ?? "codex"), slot_id: String(a.slotId ?? ""),
        }, 15000));
      case "set_default_account_slot":
        return this.pickAccountSlots(await this.rpc(h, cmd, {
          provider: String(a.provider ?? "codex"),
          slot_id: String(a.slotId ?? ""),
          ...(a.migrationScope ? { migration_scope: String(a.migrationScope) } : {}),
        }, 15000));
      case "rename_account_slot":
        return this.pickAccountSlots(await this.rpc(h, cmd, {
          provider: String(a.provider ?? "codex"),
          slot_id: String(a.slotId ?? ""),
          label: String(a.label ?? ""),
        }, 15000));
      case "set_account_failover_policy":
        return this.pickAccountSlots(await this.rpc(h, cmd, { policy: a.policy }, 15000));
      case "switch_conversation_account": {
        const reply = await this.rpc(h, cmd, {
          agent_id: agent, target_slot_id: a.targetSlotId ?? null,
          resume_partial_turn: Boolean(a.resumePartialTurn),
        }, 45000);
        return {
          agent_id: String(reply.agent_id ?? agent), from_slot_id: reply.from_slot_id ?? null,
          to_slot_id: String(reply.to_slot_id ?? ""), generation: Number(reply.generation ?? 0),
          transfer_tier: String(reply.transfer_tier ?? ""), state: reply.state,
        };
      }
      case "reconcile_conversation_failover":
        return (await this.rpc(h, cmd, {
          agent_id: agent, action: String(a.action ?? "check_if_delivered"),
        }, 15000)).state;
      case "start_account_slot_login":
        return (await this.rpc(h, cmd, {
          provider: String(a.provider ?? "antigravity"),
          slot_id: a.slotId ?? null,
          label: a.label ?? null,
          isolation_kind: a.isolationKind ?? null,
          remote_mode: Boolean(a.remoteMode),
        }, 20000)).session;
      case "submit_account_slot_login_code":
        return (await this.rpc(h, cmd, {
          session_id: String(a.sessionId ?? ""),
          code: String(a.code ?? ""),
        }, 15000)).session;
      case "cancel_account_slot_login":
        return (await this.rpc(h, cmd, {
          session_id: String(a.sessionId ?? ""),
        }, 15000)).session;
      case "get_context_occupancy": {
        if (agent.startsWith("opt_")) {
          return {
            agent_id: agent, model: "", context_window_tokens: 0,
            total_used_tokens: 0, occupancy_percent: 0, segments: [],
          };
        }
        return (await this.rpc(h, cmd, { agent_id: agent }, 15000)).breakdown;
      }
      case "get_cached_session_telemetry":
        return h.sessionTelemetry.get(agent) ?? null;
      case "get_session_telemetry": {
        const emptySnapshot: SessionTelemetrySnapshot = {
          agent_id: agent,
          last_turn: null,
          session_usage: {
            agent_id: agent,
            turns: 0,
            input_tokens: 0,
            output_tokens: 0,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            estimated_cost_usd: 0,
            cache_savings_usd: 0,
          },
          session_stats: {
            turns: 0,
            steps: 0,
            model_duration_ms: 0,
            tool_duration_ms: 0,
            active_generation_ms: 0,
            ttft_sum_ms: 0,
            ttft_samples: 0,
            output_tps: null,
            input_tokens: 0,
            output_tokens: 0,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            cost_usd: 0,
            cache_savings_usd: 0,
            cost_is_official: false,
          },
        };
        if (!agent || agent.startsWith("opt_")) {
          return emptySnapshot;
        }
        try {
          const reply = await this.rpc(h, cmd, { agent_id: agent }, 10000);
          const tel = reply.telemetry as SessionTelemetrySnapshot | undefined;
          if (tel && tel.agent_id) {
            h.sessionTelemetry.set(agent, tel);
            return tel;
          }
        } catch {
          // Legacy daemons without get_session_telemetry fall back gracefully.
        }
        return h.sessionTelemetry.get(agent) ?? emptySnapshot;
      }
      case "list_personal_agent_activity":
        return (await this.rpc(h, cmd, {
          limit: Number(a.limit ?? 50), since_ms: a.sinceMs ?? null,
        })).entries ?? [];
      case "ask_side_question": {
        await this.connect(h);
        if (!h.active) throw new Error("Host disconnected");
        const reqId = crypto.randomUUID();
        const ch = a.onEvent as { onmessage?: (ev: Record<string, unknown>) => void } | undefined;
        h.pendingSideStreams.set(reqId, { onEvent: (ev) => ch?.onmessage?.(ev), accumulated: "", lastParseAt: 0 });
        try {
          this.send(h, {
            op: cmd, request_id: reqId, agent_id: a.agentId ?? null, cwd: String(a.cwd ?? "~"),
            thread_key: a.threadKey ?? null,
            provider: String(a.provider ?? "claude_code"), acp_agent_id: a.acpAgentId ?? null,
            model: a.model ?? null, effort: a.effort ?? null, fast_mode: a.fastMode ?? null,
            question: String(a.question ?? ""), context_summary: String(a.contextSummary ?? ""),
            attachments: Array.isArray(a.attachments) ? a.attachments : [],
            quotes: Array.isArray(a.quotes) ? a.quotes : [],
            force_fresh_fork: Boolean(a.forceFreshFork), entry_id: a.entryId ?? null,
            rich_events: this.supportsRichSide(h),
          });
        } catch (err) {
          h.pendingSideStreams.delete(reqId);
          throw err;
        }
        return reqId;
      }
      case "warm_side_session": {
        if (!this.supportsRichSide(h)) {
          const base = a.agentId ? `agent:${String(a.agentId)}` : `draft:${String(a.cwd ?? "~")}`;
          const tk = typeof a.threadKey === "string" ? a.threadKey.trim() : "";
          return {
            scope_key: tk ? `${base}::${tk}` : base,
            strategy: "context_snapshot", synced_parent_seq: 0, warm: false,
          };
        }
        const reply = await this.rpc(h, cmd, {
          agent_id: a.agentId ?? null, cwd: String(a.cwd ?? "~"), thread_key: a.threadKey ?? null,
          provider: String(a.provider ?? "claude_code"), acp_agent_id: a.acpAgentId ?? null,
          model: a.model ?? null, effort: a.effort ?? null, fast_mode: a.fastMode ?? null,
        });
        return {
          scope_key: String(reply.scope_key ?? ""), strategy: String(reply.strategy ?? "context_snapshot"),
          synced_parent_seq: Number(reply.synced_parent_seq ?? 0), warm: Boolean(reply.warm),
        };
      }
      case "cancel_side_question": {
        const targetId = String(a.requestId ?? "");
        if (!this.supportsRichSide(h) || !targetId) return;
        await this.rpc(h, cmd, { target_request_id: targetId });
        return;
      }
      case "get_side_question_thread": {
        if (!this.supportsRichSide(h)) return null;
        const reply = await this.rpc(h, cmd, {
          agent_id: a.agentId ?? null, cwd: String(a.cwd ?? "~"), thread_key: a.threadKey ?? null,
        });
        const thread = reply.thread as (Record<string, unknown> & { entries?: Array<Record<string, unknown>> }) | null | undefined;
        if (!thread) return null;
        return {
          ...thread,
          entries: (thread.entries ?? []).map((e) => {
            const answer = String(e.answer ?? "");
            return {
              ...e,
              blocks: answer.trim() ? this.wasm.render_markdown_blocks(answer, e.status === "streaming") : [],
            };
          }),
        };
      }
      case "reset_side_question_thread":
        if (!this.supportsRichSide(h)) return;
        await this.rpc(h, cmd, {
          agent_id: a.agentId ?? null, cwd: String(a.cwd ?? "~"),
          thread_key: a.threadKey ?? null, clear_history: Boolean(a.clearHistory),
        });
        return;
      case "git_list_branches": {
        const reply = await this.rpc(h, cmd, { cwd: String(a.cwd ?? "") });
        const payload = reply.payload as { data?: unknown } | undefined;
        return payload?.data ?? {
          current_branch: null,
          detached_head: false,
          is_worktree: false,
          branches: [],
        };
      }
      case "git_checkout_branch": {
        const cwdStr = String(a.cwd ?? "");
        const reply = await this.rpc(
          h,
          cmd,
          {
            cwd: cwdStr,
            branch: String(a.branch ?? ""),
            create: Boolean(a.create),
            start_point: a.startPoint ?? null,
          },
          20000,
        );
        this.requestRefresh(h, "get_git_status", { cwd: cwdStr });
        this.handler?.({
          kind: "git_changed",
          revision: ++this.revision,
          host_id: h.profile.host_id,
          cwd: cwdStr,
        });
        this.handler?.({
          kind: "host_changed",
          revision: ++this.revision,
          host_id: h.profile.host_id,
        });
        return reply.result;
      }
      case "promote_side_question_to_session": {
        const target = a.worktree || a.branch || a.baseRef
          ? { kind: "new_worktree", branch: a.branch ?? null, base_ref: a.baseRef ?? null }
          : { kind: "same_directory" };
        const reply = await this.rpc(h, cmd, {
          agent_id: a.agentId ?? null, cwd: String(a.cwd ?? "~"),
          thread_key: a.threadKey ?? null, target,
          title: a.title ?? null, initial_prompt: a.initialPrompt ?? null,
        });
        return { agent: reply.agent, workspace: reply.workspace ?? null };
      }
    }
    throw new Error("This action is unavailable in Orbit Web (" + cmd + ")");
  }
}
