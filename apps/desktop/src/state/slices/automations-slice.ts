import { orbitIpc } from "@/lib/orbit-ipc";
import type * as T from "@/lib/orbit-ipc";
import { resolveSidePanelScopeKey } from "../side-panel-scope";
import {
  MAX_SESSION_TELEMETRY_ENTRIES,
  fileCacheKey,
  upsertLruRecord,
} from "../store-helpers";
import type { OrbitStoreContext } from "../store-runtime";
import type { OrbitUiState } from "../store-types";

type GuardianHostState = OrbitUiState["guardianByHost"][string];
type PermissionRulesHostState = OrbitUiState["permissionRulesByHost"][string];
type ImChannelsHostState = OrbitUiState["imChannelsByHost"][string];
type PushHostState = OrbitUiState["pushByHost"][string];
type LifecycleHooksScopeState = OrbitUiState["lifecycleHooksByScope"][string];
type EventTriggersHostState = OrbitUiState["eventTriggersByHost"][string];
type BrowserHostState = OrbitUiState["browserByHost"][string];
type LspServersScopeState = OrbitUiState["lspServersByWorkspace"][string];
type LspDiagFileState = OrbitUiState["lspDiagnosticsByFile"][string];

const MAX_LSP_DIAG = 40;
const MAX_LSP_SERVERS = 16;
const MAX_HOOKS = 16;

const DEF_GUARDIAN: GuardianHostState = { status: "idle", config: null, recentAudits: [], saving: false, error: null };
const DEF_PERM: PermissionRulesHostState = { status: "idle", rules: [], saving: false, error: null };
const DEF_IM: ImChannelsHostState = { status: "idle", channels: [], bindings: [], baseWebhookUrl: "", saving: false, error: null };
const DEF_PUSH: PushHostState = { status: "idle", devices: [], preferences: null, saving: false, testing: false, error: null };
const DEF_HOOKS: LifecycleHooksScopeState = { status: "idle", hooks: [], recentExecutions: [], projectHooksTrusted: false, error: null };
const DEF_TRIGGERS: EventTriggersHostState = { status: "idle", triggers: [], recentDeliveries: [], baseWebhookUrl: "http://127.0.0.1:6868", error: null };
const DEF_BROWSER: BrowserHostState = {
  status: "idle", sessions: [], policy: null, chromeBinary: null,
  activeSessionId: null, elementsBySession: {}, textExcerptBySession: {}, busy: false, error: null,
};

function turnTelemetryEqual(a: T.TurnTelemetry | null | undefined, b: T.TurnTelemetry | null | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.output_tps === b.output_tps &&
    a.ttft_ms === b.ttft_ms &&
    a.active_generation_ms === b.active_generation_ms &&
    (a.timed_output_tokens ?? 0) === (b.timed_output_tokens ?? 0) &&
    a.total_duration_ms === b.total_duration_ms &&
    (a.steps ?? 0) === (b.steps ?? 0) &&
    (a.model_duration_ms ?? 0) === (b.model_duration_ms ?? 0) &&
    (a.tool_duration_ms ?? 0) === (b.tool_duration_ms ?? 0) &&
    (a.ttft_sum_ms ?? 0) === (b.ttft_sum_ms ?? 0) &&
    (a.ttft_samples ?? 0) === (b.ttft_samples ?? 0) &&
    a.input_tokens === b.input_tokens &&
    a.output_tokens === b.output_tokens &&
    a.cache_read_tokens === b.cache_read_tokens &&
    a.cache_write_tokens === b.cache_write_tokens &&
    a.estimated_cost_usd === b.estimated_cost_usd &&
    Boolean(a.cost_is_official) === Boolean(b.cost_is_official) &&
    a.is_streaming === b.is_streaming &&
    a.is_estimated === b.is_estimated &&
    (a.model ?? null) === (b.model ?? null) &&
    a.updated_at_ms === b.updated_at_ms
  );
}

function sessionStatsEqual(
  a: T.SessionTelemetryStats | undefined,
  b: T.SessionTelemetryStats | undefined,
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.turns === b.turns &&
    a.steps === b.steps &&
    a.model_duration_ms === b.model_duration_ms &&
    a.tool_duration_ms === b.tool_duration_ms &&
    a.active_generation_ms === b.active_generation_ms &&
    a.ttft_sum_ms === b.ttft_sum_ms &&
    a.ttft_samples === b.ttft_samples &&
    (a.output_tps ?? null) === (b.output_tps ?? null) &&
    a.input_tokens === b.input_tokens &&
    a.output_tokens === b.output_tokens &&
    a.cache_read_tokens === b.cache_read_tokens &&
    a.cache_write_tokens === b.cache_write_tokens &&
    a.cost_usd === b.cost_usd &&
    a.cache_savings_usd === b.cache_savings_usd &&
    a.cost_is_official === b.cost_is_official
  );
}

function telemetrySnapshotEqual(
  a: T.SessionTelemetrySnapshot | undefined,
  b: T.SessionTelemetrySnapshot,
): boolean {
  if (!a) return false;
  return (
    a.agent_id === b.agent_id &&
    turnTelemetryEqual(a.last_turn, b.last_turn) &&
    sessionStatsEqual(a.session_stats, b.session_stats) &&
    a.session_usage.turns === b.session_usage.turns &&
    a.session_usage.input_tokens === b.session_usage.input_tokens &&
    a.session_usage.output_tokens === b.session_usage.output_tokens &&
    a.session_usage.cache_read_tokens === b.session_usage.cache_read_tokens &&
    a.session_usage.cache_write_tokens === b.session_usage.cache_write_tokens &&
    a.session_usage.estimated_cost_usd === b.session_usage.estimated_cost_usd &&
    a.session_usage.cache_savings_usd === b.session_usage.cache_savings_usd
  );
}

function compareConditionalTimers(a: T.ConditionalTimerRecord, b: T.ConditionalTimerRecord): number {
  const aArmed = a.state === "armed";
  const bArmed = b.state === "armed";
  if (aArmed !== bArmed) return aArmed ? -1 : 1;
  return aArmed ? a.fire_at_ms - b.fire_at_ms : (b.resolved_at_ms ?? b.created_at_ms) - (a.resolved_at_ms ?? a.created_at_ms);
}

function normalizeHooksScope(hostId: string, cwd: string | null) {
  const normalizedCwd = cwd && cwd.trim() && cwd.trim() !== "~" ? cwd.trim() : null;
  return { normalizedCwd, scopeKey: `${hostId}::${normalizedCwd ?? "__global__"}` };
}

function resolveBrowserActiveId(prevActive: string | null | undefined, sessions: readonly T.BrowserSessionSummary[], excludeId?: string): string | null {
  return prevActive && prevActive !== excludeId && sessions.some((x) => x.session_id === prevActive)
    ? prevActive
    : (sessions[0]?.session_id ?? null);
}

const toGuardianReady = (snap: T.GuardianConfigSnapshotView): GuardianHostState => ({
  status: "ready", config: snap.config, recentAudits: snap.recent_audits, saving: false, error: null,
});
const toImReady = (snap: T.ImChannelsSnapshotView): ImChannelsHostState => ({
  status: "ready", channels: snap.channels, bindings: snap.bindings, baseWebhookUrl: snap.base_webhook_url, saving: false, error: null,
});
const toPushReady = (snap: T.PushDevicesSnapshotView): PushHostState => ({
  status: "ready", devices: snap.devices, preferences: snap.preferences, saving: false, testing: false, error: null,
});
const toHooksReady = (snap: T.LifecycleHooksSnapshotView): LifecycleHooksScopeState => ({
  status: "ready", hooks: snap.hooks, recentExecutions: snap.recent_executions, projectHooksTrusted: snap.project_hooks_trusted, error: null,
});
const toTriggersReady = (snap: T.EventTriggersSnapshotView): EventTriggersHostState => ({
  status: "ready", triggers: snap.triggers, recentDeliveries: snap.recent_deliveries, baseWebhookUrl: snap.base_webhook_url, error: null,
});

export function createAutomationsSlice(ctx: OrbitStoreContext) {
  const { dispatchDesktopNotification, getState, notifyToast, setState } = ctx;

  let nextLspGotoSeq = 0;
  const seqs = {
    lspDiag: new Map<string, number>(),
    lspServers: new Map<string, number>(),
    browser: new Map<string, number>(),
    hooks: new Map<string, number>(),
    triggers: new Map<string, number>(),
    guardian: new Map<string, number>(),
    permRules: new Map<string, number>(),
    im: new Map<string, number>(),
    push: new Map<string, number>(),
    pathRules: new Map<string, number>(),
    mcp: new Map<string, number>(),
  };

  const nextSeq = (map: Map<string, number>, key: string): number => {
    const seq = (map.get(key) ?? 0) + 1;
    map.set(key, seq);
    return seq;
  };
  const isCurrent = (map: Map<string, number>, key: string, seq: number): boolean => map.get(key) === seq;

  const setMapEntry = <K extends keyof OrbitUiState, V>(
    field: K, key: string, updater: (prev: V | undefined) => V | null, lruLimit?: number,
  ) => {
    setState((s) => {
      const rec = s[field] as unknown as Record<string, V>;
      const nextVal = updater(rec[key]);
      if (nextVal === null) return s;
      return { ...s, [field]: lruLimit ? upsertLruRecord(rec, key, nextVal, lruLimit) : { ...rec, [key]: nextVal } };
    });
  };

  /** Generic sequence-guarded loader for per-host / per-scope record maps. */
  async function loadSeqRecord<K extends keyof OrbitUiState, V, R>(opts: {
    field: K; seqMap: Map<string, number>; key: string; lruLimit?: number;
    onStart?: (prev: V | undefined) => V | null;
    fetch: () => Promise<R>;
    onReady: (res: R, prev: V | undefined) => V;
    onError?: (err: unknown, prev: V | undefined) => V;
    fallback: R;
  }): Promise<R> {
    const seq = nextSeq(opts.seqMap, opts.key);
    if (opts.onStart) setMapEntry<K, V>(opts.field, opts.key, opts.onStart, opts.lruLimit);
    try {
      const res = await opts.fetch();
      if (!isCurrent(opts.seqMap, opts.key, seq)) return opts.fallback;
      setMapEntry<K, V>(opts.field, opts.key, (prev) => opts.onReady(res, prev), opts.lruLimit);
      return res;
    } catch (err) {
      if (!isCurrent(opts.seqMap, opts.key, seq)) return opts.fallback;
      if (opts.onError) setMapEntry<K, V>(opts.field, opts.key, (prev) => opts.onError!(err, prev), opts.lruLimit);
      return opts.fallback;
    }
  }

  /** Generic sequence-guarded mutation for per-host / per-scope record maps. */
  async function mutateSeqRecord<K extends keyof OrbitUiState, V, R>(opts: {
    field: K; seqMap?: Map<string, number>; key: string; lruLimit?: number;
    onStart?: (prev: V | undefined) => V | null;
    run: () => Promise<R>;
    onReady: (res: R, prev: V | undefined) => V;
    onError?: (err: unknown, prev: V | undefined) => V | null;
    successToast?: string;
    errorToastPrefix?: string;
    rethrow?: boolean;
    returnStaleResult?: boolean;
  }): Promise<R | null> {
    const seq = opts.seqMap ? nextSeq(opts.seqMap, opts.key) : 0;
    if (opts.onStart) setMapEntry<K, V>(opts.field, opts.key, opts.onStart, opts.lruLimit);
    try {
      const res = await opts.run();
      if (opts.seqMap && !isCurrent(opts.seqMap, opts.key, seq)) {
        return opts.returnStaleResult ? res : null;
      }
      setMapEntry<K, V>(opts.field, opts.key, (prev) => opts.onReady(res, prev), opts.lruLimit);
      if (opts.successToast) notifyToast(opts.successToast);
      return res;
    } catch (err) {
      if (!opts.seqMap || isCurrent(opts.seqMap, opts.key, seq)) {
        if (opts.onError) setMapEntry<K, V>(opts.field, opts.key, (prev) => opts.onError!(err, prev), opts.lruLimit);
      }
      if (opts.errorToastPrefix !== undefined) {
        notifyToast(opts.errorToastPrefix ? `${opts.errorToastPrefix}: ${String(err)}` : String(err));
      }
      if (opts.rethrow) throw err;
      return null;
    }
  }

  const updateHostDetail = (hostId: string, updater: (d: NonNullable<OrbitUiState["hostDetails"][string]>) => NonNullable<OrbitUiState["hostDetails"][string]>) => {
    setState((s) => {
      const detail = s.hostDetails[hostId];
      return detail ? { ...s, hostDetails: { ...s.hostDetails, [hostId]: updater(detail) } } : s;
    });
  };

  const upsertTimerInHost = (hostId: string, timer: T.ConditionalTimerRecord) =>
    updateHostDetail(hostId, (d) => ({
      ...d,
      conditional_timers: [timer, ...(d.conditional_timers ?? []).filter((t) => t.timer_id !== timer.timer_id)].sort(compareConditionalTimers),
    }));

  const upsertGoalInHost = (hostId: string, goal: T.GoalRunRecord, replaceInPlace: boolean) =>
    updateHostDetail(hostId, (d) => {
      const prev = d.goal_runs ?? [];
      const next = replaceInPlace && prev.some((g) => g.goal_id === goal.goal_id)
        ? prev.map((g) => (g.goal_id === goal.goal_id ? goal : g))
        : [goal, ...prev.filter((g) => g.goal_id !== goal.goal_id)];
      return { ...d, goal_runs: next };
    });

  const runHostReloadOp = async <R,>(
    hostId: string, op: () => Promise<R>, onToast: (res: R) => string | null, errPrefix: string,
  ): Promise<R | null> => {
    try {
      const res = await op();
      const msg = onToast(res);
      if (msg) notifyToast(msg);
      void ctx.actions.reloadHostDetail(hostId, true);
      return res;
    } catch (err) {
      notifyToast(`${errPrefix}: ${String(err)}`);
      return null;
    }
  };

  const toBrowserReady = (snap: T.BrowserSessionsSnapshotView, prev: BrowserHostState | undefined, dropSessionId?: string): BrowserHostState => {
    const elementsBySession = dropSessionId ? { ...(prev?.elementsBySession ?? {}) } : (prev?.elementsBySession ?? {});
    const textExcerptBySession = dropSessionId ? { ...(prev?.textExcerptBySession ?? {}) } : (prev?.textExcerptBySession ?? {});
    if (dropSessionId) {
      delete elementsBySession[dropSessionId];
      delete textExcerptBySession[dropSessionId];
    }
    return {
      status: "ready", sessions: snap.sessions, policy: snap.policy, chromeBinary: snap.chrome_binary ?? null,
      activeSessionId: resolveBrowserActiveId(prev?.activeSessionId, snap.sessions, dropSessionId),
      elementsBySession, textExcerptBySession, busy: false, error: null,
    };
  };

  const runMcpOp = async (hostId: string, call: () => Promise<T.ExternalMcpServerRecord[]>) => {
    const seq = nextSeq(seqs.mcp, hostId);
    const servers = await call();
    if (isCurrent(seqs.mcp, hostId, seq)) setMapEntry("externalMcpServersByHost", hostId, () => servers);
    return servers;
  };

  const runPathRulesOp = async (hostId: string, cwd: string, call: () => Promise<T.PathRulesSnapshotView>) => {
    const scopeKey = `${hostId}::${cwd}`;
    const seq = nextSeq(seqs.pathRules, scopeKey);
    const snap = await call();
    if (isCurrent(seqs.pathRules, scopeKey, seq)) setMapEntry("pathRulesByScope", scopeKey, () => snap);
    return snap;
  };

  const currentSidePanelScopeKey = (s: OrbitUiState) =>
    s.sidePanelScopeKey ??
    resolveSidePanelScopeKey({
      selectedHostId: s.selectedHostId, selectedAgentId: s.selectedAgentId,
      isDraftNewSession: s.isDraftNewSession, hostDetails: s.hostDetails, archivedThreads: s.archivedThreads,
    });

  return {
    // Guardian & Permission Rules
    loadGuardianConfig: (hostId: string): Promise<T.GuardianConfigSnapshotView | null> =>
      !hostId ? Promise.resolve(null) : loadSeqRecord<"guardianByHost", GuardianHostState, T.GuardianConfigSnapshotView | null>({
        field: "guardianByHost", seqMap: seqs.guardian, key: hostId, fallback: null,
        onStart: (prev) => (prev?.status === "ready" ? null : { ...(prev ?? DEF_GUARDIAN), status: "loading", error: null }),
        fetch: () => orbitIpc.getGuardianConfig(hostId),
        onReady: (snap) => toGuardianReady(snap!),
        onError: (err, prev) => ({ ...(prev ?? DEF_GUARDIAN), status: "error", saving: false, error: String(err) }),
      }),

    updateGuardianConfig(hostId: string, config: T.GuardianPolicyConfig): Promise<T.GuardianConfigSnapshotView | null> {
      if (!hostId) return Promise.resolve(null);
      const prevConfig = getState().guardianByHost[hostId]?.config ?? null;
      return mutateSeqRecord<"guardianByHost", GuardianHostState, T.GuardianConfigSnapshotView>({
        field: "guardianByHost", seqMap: seqs.guardian, key: hostId, errorToastPrefix: "Guardian update failed",
        onStart: (prev) => ({ ...(prev ?? DEF_GUARDIAN), status: prev?.status ?? "ready", config, saving: true, error: null }),
        run: () => orbitIpc.updateGuardianConfig(hostId, config),
        onReady: toGuardianReady,
        onError: (err, prev) => ({ ...(prev ?? DEF_GUARDIAN), status: "error", config: prevConfig, saving: false, error: String(err) }),
      });
    },

    loadPermissionRules: (hostId: string, projectCwd?: string | null): Promise<T.PermissionRuleRecord[] | null> =>
      !hostId ? Promise.resolve(null) : loadSeqRecord<"permissionRulesByHost", PermissionRulesHostState, T.PermissionRuleRecord[] | null>({
        field: "permissionRulesByHost", seqMap: seqs.permRules, key: hostId, fallback: null,
        onStart: (prev) => (prev?.status === "ready" ? null : { ...(prev ?? DEF_PERM), status: "loading", error: null }),
        fetch: () => orbitIpc.listPermissionRules(hostId, projectCwd ?? null),
        onReady: (rules) => ({ status: "ready", rules: rules!, saving: false, error: null }),
        onError: (err, prev) => ({ ...(prev ?? DEF_PERM), status: "error", saving: false, error: String(err) }),
      }),

    upsertPermissionRule: (hostId: string, rule: T.UpsertPermissionRuleInput): Promise<T.PermissionRuleRecord | null> =>
      !hostId ? Promise.resolve(null) : mutateSeqRecord<"permissionRulesByHost", PermissionRulesHostState, T.PermissionRuleRecord>({
        field: "permissionRulesByHost", key: hostId, errorToastPrefix: "",
        onStart: (prev) => ({ ...(prev ?? DEF_PERM), status: prev?.status ?? "ready", saving: true, error: null }),
        run: () => orbitIpc.upsertPermissionRule(hostId, rule),
        onReady: (saved, prev) => {
          const cur = prev?.rules ?? [];
          return { status: "ready", rules: cur.some((r) => r.id === saved.id) ? cur.map((r) => (r.id === saved.id ? saved : r)) : [saved, ...cur], saving: false, error: null };
        },
        onError: (err, prev) => ({ ...(prev ?? DEF_PERM), status: prev?.status ?? "ready", saving: false, error: String(err) }),
      }),

    async deletePermissionRule(hostId: string, ruleId: string): Promise<boolean> {
      if (!hostId || !ruleId) return false;
      const res = await mutateSeqRecord<"permissionRulesByHost", PermissionRulesHostState, boolean>({
        field: "permissionRulesByHost", key: hostId, errorToastPrefix: "",
        onStart: (prev) => ({ ...(prev ?? DEF_PERM), status: prev?.status ?? "ready", saving: true, error: null }),
        run: () => orbitIpc.deletePermissionRule(hostId, ruleId),
        onReady: (_, prev) => ({ status: "ready", rules: (prev?.rules ?? []).filter((r) => r.id !== ruleId), saving: false, error: null }),
        onError: (err, prev) => ({ ...(prev ?? DEF_PERM), status: prev?.status ?? "ready", saving: false, error: String(err) }),
      });
      return Boolean(res);
    },

    // IM Channels & Push Notifications
    loadImChannels: (hostId: string): Promise<T.ImChannelsSnapshotView | null> =>
      !hostId ? Promise.resolve(null) : loadSeqRecord<"imChannelsByHost", ImChannelsHostState, T.ImChannelsSnapshotView | null>({
        field: "imChannelsByHost", seqMap: seqs.im, key: hostId, fallback: null,
        onStart: (prev) => (prev?.status === "ready" ? null : { ...(prev ?? DEF_IM), status: "loading", error: null }),
        fetch: () => orbitIpc.listImChannels(hostId),
        onReady: (snap) => toImReady(snap!),
        onError: (err, prev) => ({ ...(prev ?? DEF_IM), status: "error", saving: false, error: String(err) }),
      }),

    upsertImChannel: (hostId: string, request: T.UpsertImChannelRequest): Promise<T.ImChannelsSnapshotView | null> =>
      !hostId ? Promise.resolve(null) : mutateSeqRecord<"imChannelsByHost", ImChannelsHostState, T.ImChannelsSnapshotView>({
        field: "imChannelsByHost", seqMap: seqs.im, key: hostId, errorToastPrefix: "IM channel save failed",
        onStart: (prev) => ({ ...(prev ?? DEF_IM), status: prev?.status ?? "ready", saving: true, error: null }),
        run: () => orbitIpc.upsertImChannel(hostId, request),
        onReady: toImReady,
        onError: (err, prev) => ({ ...(prev ?? DEF_IM), status: prev?.status ?? "ready", saving: false, error: String(err) }),
      }),

    deleteImChannel: (hostId: string, channelId: string): Promise<T.ImChannelsSnapshotView | null> =>
      !hostId || !channelId ? Promise.resolve(null) : mutateSeqRecord<"imChannelsByHost", ImChannelsHostState, T.ImChannelsSnapshotView>({
        field: "imChannelsByHost", seqMap: seqs.im, key: hostId, errorToastPrefix: "Delete IM channel failed",
        run: () => orbitIpc.deleteImChannel(hostId, channelId),
        onReady: toImReady,
      }),

    async testImChannel(hostId: string, channelId: string, targetChatId: string, message: string): Promise<T.ImChannelTestResultView> {
      try {
        const res = await orbitIpc.testImChannel(hostId, channelId, targetChatId, message);
        void ctx.actions.loadImChannels(hostId);
        return res;
      } catch (err) {
        return { ok: false, detail: String(err) };
      }
    },

    loadPushDevices: (hostId: string): Promise<T.PushDevicesSnapshotView | null> =>
      !hostId ? Promise.resolve(null) : loadSeqRecord<"pushByHost", PushHostState, T.PushDevicesSnapshotView | null>({
        field: "pushByHost", seqMap: seqs.push, key: hostId, fallback: null,
        onStart: (prev) => ({ ...(prev ?? DEF_PUSH), status: "loading", error: null }),
        fetch: () => orbitIpc.listPushDevices(hostId),
        onReady: (snap) => toPushReady(snap!),
        onError: (err, prev) => ({ ...(prev ?? DEF_PUSH), status: "error", saving: false, testing: false, error: String(err) }),
      }),

    updatePushPreferences: (hostId: string, request: T.UpdatePushPreferencesRequest): Promise<T.PushDevicesSnapshotView | null> =>
      !hostId ? Promise.resolve(null) : mutateSeqRecord<"pushByHost", PushHostState, T.PushDevicesSnapshotView>({
        field: "pushByHost", seqMap: seqs.push, key: hostId, successToast: "Push settings saved", errorToastPrefix: "Save push settings failed",
        onStart: (prev) => ({ ...(prev ?? DEF_PUSH), status: prev?.status ?? "ready", saving: true, error: null }),
        run: () => orbitIpc.updatePushPreferences(hostId, request),
        onReady: toPushReady,
        onError: (err, prev) => ({ ...(prev ?? DEF_PUSH), status: prev?.status ?? "ready", saving: false, testing: false, error: String(err) }),
      }),

    unregisterPushDevice: (hostId: string, deviceId: string): Promise<T.PushDevicesSnapshotView | null> =>
      !hostId || !deviceId ? Promise.resolve(null) : mutateSeqRecord<"pushByHost", PushHostState, T.PushDevicesSnapshotView>({
        field: "pushByHost", seqMap: seqs.push, key: hostId, successToast: "Device removed", errorToastPrefix: "Remove device failed",
        run: () => orbitIpc.unregisterPushDevice(hostId, deviceId),
        onReady: toPushReady,
      }),

    async testPushNotification(hostId: string, deviceId?: string | null): Promise<T.PushTestResultView> {
      if (!hostId) return { attempted: 0, delivered: 0, detail: "No host selected." };
      setMapEntry<"pushByHost", PushHostState>("pushByHost", hostId, (prev) => ({ ...(prev ?? DEF_PUSH), status: prev?.status ?? "ready", testing: true, error: null }));
      try {
        const res = await orbitIpc.testPushNotification(hostId, deviceId ?? null);
        setMapEntry<"pushByHost", PushHostState>("pushByHost", hostId, (prev) => ({ ...(prev ?? DEF_PUSH), status: prev?.status ?? "ready", testing: false }));
        notifyToast(res.detail);
        void ctx.actions.loadPushDevices(hostId);
        return res;
      } catch (err) {
        const detail = String(err);
        setMapEntry<"pushByHost", PushHostState>("pushByHost", hostId, (prev) => ({ ...(prev ?? DEF_PUSH), status: prev?.status ?? "ready", saving: false, testing: false, error: detail }));
        notifyToast(`Test push failed: ${detail}`);
        return { attempted: 0, delivered: 0, detail };
      }
    },

    sendTestDesktopNotification(): boolean {
      const snap = getState();
      const hostId = snap.selectedHostId ?? snap.fleet.hosts[0]?.host_id ?? "";
      const hostName = snap.fleet.hosts.find((h) => h.host_id === hostId)?.display_name ?? "Orbit";
      const ok = dispatchDesktopNotification({
        title: `Orbit · ${hostName}`, body: "Click to focus Orbit and jump to your active session.",
        hostId, agentId: snap.selectedAgentId, tag: "orbit-desktop-test", forceEvenIfVisible: true,
      });
      notifyToast(ok ? "Desktop test notification sent" : "Enable desktop notification permission first");
      return ok;
    },

    // LSP, Conditional Timers, Usage & Context Occupancy
    loadLspServers: (hostId: string, cwd: string): Promise<T.LspServerStatus[]> =>
      !hostId || !cwd || cwd === "~" ? Promise.resolve([]) : loadSeqRecord<"lspServersByWorkspace", LspServersScopeState, T.LspServerStatus[]>({
        field: "lspServersByWorkspace", seqMap: seqs.lspServers, key: `${hostId}::${cwd}`, lruLimit: MAX_LSP_SERVERS, fallback: [],
        onStart: (prev) => (prev?.status === "ready" ? null : { status: "loading", servers: prev?.servers ?? [], error: null }),
        fetch: () => orbitIpc.listLspServers(hostId, cwd),
        onReady: (servers) => ({ status: "ready", servers, error: null }),
        onError: (err, prev) => ({ status: "error", servers: prev?.servers ?? [], error: String(err) }),
      }),

    async restartLspServer(hostId: string, cwd: string, serverId: string): Promise<void> {
      if (!hostId || !cwd || cwd === "~" || !serverId) return;
      await mutateSeqRecord<"lspServersByWorkspace", LspServersScopeState, T.LspServerStatus[]>({
        field: "lspServersByWorkspace", seqMap: seqs.lspServers, key: `${hostId}::${cwd}`, lruLimit: MAX_LSP_SERVERS,
        run: () => orbitIpc.restartLspServer(hostId, cwd, serverId),
        onReady: (servers) => ({ status: "ready", servers, error: null }),
        successToast: `Restarted ${serverId}`,
        errorToastPrefix: "Restart failed",
      });
    },

    async refreshConditionalTimers(hostId: string, agentId?: string | null, includeResolved = true): Promise<T.ConditionalTimerRecord[]> {
      if (!hostId) return [];
      const timers = await orbitIpc.listConditionalTimers(hostId, agentId, includeResolved);
      if (!agentId && includeResolved) updateHostDetail(hostId, (d) => ({ ...d, conditional_timers: timers }));
      return timers;
    },

    async createConditionalTimer(params: { hostId: string; agentId: string; durationSeconds: number; prompt: string; condition: T.TimerCondition }): Promise<T.ConditionalTimerRecord> {
      const created = await orbitIpc.createConditionalTimer(params);
      upsertTimerInHost(params.hostId, created);
      return created;
    },

    async cancelConditionalTimer(hostId: string, timerId: string): Promise<T.ConditionalTimerRecord> {
      const updated = await orbitIpc.cancelConditionalTimer(hostId, timerId);
      upsertTimerInHost(hostId, updated);
      return updated;
    },

    async fireConditionalTimerNow(hostId: string, timerId: string): Promise<T.ConditionalTimerRecord> {
      const updated = await orbitIpc.fireConditionalTimerNow(hostId, timerId);
      upsertTimerInHost(hostId, updated);
      return updated;
    },

    getUsageInsights: (hostId: string, days = 7): Promise<T.UsageInsightsSnapshot> => orbitIpc.getUsageInsights(hostId, days),
    getContextOccupancy: (hostId: string, agentId: string): Promise<T.ContextOccupancyBreakdown> => orbitIpc.getContextOccupancy(hostId, agentId),

    async refreshSessionTelemetry(hostId: string, agentId: string): Promise<T.SessionTelemetrySnapshot | null> {
      if (!hostId || !agentId || agentId.startsWith("opt_")) return null;
      try {
        const snap = await orbitIpc.getSessionTelemetry(hostId, agentId);
        if (ctx.isDisposed() || snap.agent_id !== agentId) return null;
        const key = `${hostId}::${agentId}`;
        setState((s) => {
          const prev = s.sessionTelemetryByScope[key];
          if (
            prev &&
            prev.session_usage.turns >= snap.session_usage.turns &&
            prev.last_turn &&
            (!snap.last_turn || prev.last_turn.updated_at_ms > snap.last_turn.updated_at_ms)
          ) {
            return s;
          }
          return telemetrySnapshotEqual(prev, snap)
            ? s
            : {
                ...s,
                sessionTelemetryByScope: upsertLruRecord(
                  s.sessionTelemetryByScope,
                  key,
                  snap,
                  MAX_SESSION_TELEMETRY_ENTRIES,
                ),
              };
        });
        return snap;
      } catch {
        return null;
      }
    },

    async syncCachedSessionTelemetry(hostId: string, agentId: string): Promise<void> {
      if (!hostId || !agentId || agentId.startsWith("opt_")) return;
      try {
        const snap = await orbitIpc.getCachedSessionTelemetry(hostId, agentId);
        if (!snap || ctx.isDisposed() || snap.agent_id !== agentId) return;
        const key = `${hostId}::${agentId}`;
        setState((s) => {
          const prev = s.sessionTelemetryByScope[key];
          if (
            prev &&
            prev.session_usage.turns >= snap.session_usage.turns &&
            prev.last_turn &&
            (!snap.last_turn || prev.last_turn.updated_at_ms > snap.last_turn.updated_at_ms)
          ) {
            return s;
          }
          return telemetrySnapshotEqual(prev, snap)
            ? s
            : {
                ...s,
                sessionTelemetryByScope: upsertLruRecord(
                  s.sessionTelemetryByScope,
                  key,
                  snap,
                  MAX_SESSION_TELEMETRY_ENTRIES,
                ),
              };
        });
      } catch {
        // Ignore legacy daemons
      }
    },

    // Lifecycle Hooks & Event Triggers
    loadLifecycleHooks(hostId: string, cwd: string | null): Promise<T.LifecycleHooksSnapshotView | null> {
      if (!hostId) return Promise.resolve(null);
      const { normalizedCwd, scopeKey } = normalizeHooksScope(hostId, cwd);
      return loadSeqRecord<"lifecycleHooksByScope", LifecycleHooksScopeState, T.LifecycleHooksSnapshotView | null>({
        field: "lifecycleHooksByScope", seqMap: seqs.hooks, key: scopeKey, lruLimit: MAX_HOOKS, fallback: null,
        onStart: (prev) => (prev?.status === "ready" ? null : { ...(prev ?? DEF_HOOKS), status: "loading", error: null }),
        fetch: () => orbitIpc.listLifecycleHooks(hostId, normalizedCwd),
        onReady: (snap) => toHooksReady(snap!),
        onError: (err, prev) => ({ ...(prev ?? DEF_HOOKS), status: "error", error: String(err) }),
      });
    },

    async upsertLifecycleHook(hostId: string, cwd: string | null, hook: T.LifecycleHookRule): Promise<T.LifecycleHooksSnapshotView> {
      const { normalizedCwd, scopeKey } = normalizeHooksScope(hostId, cwd);
      return (await mutateSeqRecord<"lifecycleHooksByScope", LifecycleHooksScopeState, T.LifecycleHooksSnapshotView>({
        field: "lifecycleHooksByScope", seqMap: seqs.hooks, key: scopeKey, lruLimit: MAX_HOOKS,
        run: () => orbitIpc.upsertLifecycleHook(hostId, normalizedCwd, hook),
        onReady: toHooksReady, errorToastPrefix: "Hook update failed", rethrow: true, returnStaleResult: true,
      }))!;
    },

    async deleteLifecycleHook(hostId: string, cwd: string | null, hookId: string, scope: T.HookScope): Promise<T.LifecycleHooksSnapshotView> {
      const { normalizedCwd, scopeKey } = normalizeHooksScope(hostId, cwd);
      const snap = (await mutateSeqRecord<"lifecycleHooksByScope", LifecycleHooksScopeState, T.LifecycleHooksSnapshotView>({
        field: "lifecycleHooksByScope", seqMap: seqs.hooks, key: scopeKey, lruLimit: MAX_HOOKS,
        run: () => orbitIpc.deleteLifecycleHook(hostId, normalizedCwd, hookId, scope),
        onReady: toHooksReady, rethrow: true, returnStaleResult: true,
      }))!;
      notifyToast("Hook deleted");
      return snap;
    },

    async setProjectHooksTrust(hostId: string, cwd: string, trusted: boolean): Promise<T.LifecycleHooksSnapshotView> {
      return (await mutateSeqRecord<"lifecycleHooksByScope", LifecycleHooksScopeState, T.LifecycleHooksSnapshotView>({
        field: "lifecycleHooksByScope", seqMap: seqs.hooks, key: `${hostId}::${cwd}`, lruLimit: MAX_HOOKS,
        run: () => orbitIpc.setProjectHooksTrust(hostId, cwd, trusted),
        onReady: toHooksReady,
        successToast: trusted ? "Project hooks trusted" : "Project hook trust revoked",
        errorToastPrefix: "Trust update failed", rethrow: true, returnStaleResult: true,
      }))!;
    },

    async testLifecycleHook(hostId: string, cwd: string | null, hookId: string, samplePayload: Record<string, unknown>): Promise<T.HookExecutionRecord> {
      const { normalizedCwd, scopeKey } = normalizeHooksScope(hostId, cwd);
      try {
        const record = await orbitIpc.testLifecycleHook(hostId, normalizedCwd, hookId, samplePayload);
        setMapEntry<"lifecycleHooksByScope", LifecycleHooksScopeState>(
          "lifecycleHooksByScope", scopeKey,
          (prev) => prev ? { ...prev, recentExecutions: [record, ...prev.recentExecutions.filter((r) => r.id !== record.id)].slice(0, 100) } : null,
          MAX_HOOKS,
        );
        notifyToast(`${record.hook_name}: ${record.decision.toUpperCase()} (${record.duration_ms}ms)`);
        return record;
      } catch (err) {
        notifyToast(`Hook test failed: ${String(err)}`);
        throw err;
      }
    },

    loadEventTriggers: (hostId: string): Promise<T.EventTriggersSnapshotView | null> =>
      !hostId ? Promise.resolve(null) : loadSeqRecord<"eventTriggersByHost", EventTriggersHostState, T.EventTriggersSnapshotView | null>({
        field: "eventTriggersByHost", seqMap: seqs.triggers, key: hostId, fallback: null,
        onStart: (prev) => (prev?.status === "ready" ? null : { ...(prev ?? DEF_TRIGGERS), status: "loading", error: null }),
        fetch: () => orbitIpc.listEventTriggers(hostId),
        onReady: (snap) => toTriggersReady(snap!),
        onError: (err, prev) => ({ ...(prev ?? DEF_TRIGGERS), status: "error", error: String(err) }),
      }),

    async upsertEventTrigger(req: T.UpsertEventTriggerRequest): Promise<T.EventTriggersSnapshotView> {
      return (await mutateSeqRecord<"eventTriggersByHost", EventTriggersHostState, T.EventTriggersSnapshotView>({
        field: "eventTriggersByHost", seqMap: seqs.triggers, key: req.host_id,
        run: () => orbitIpc.upsertEventTrigger(req), onReady: toTriggersReady,
        errorToastPrefix: "Trigger save failed", rethrow: true, returnStaleResult: true,
      }))!;
    },

    async deleteEventTrigger(hostId: string, triggerId: string): Promise<T.EventTriggersSnapshotView> {
      return (await mutateSeqRecord<"eventTriggersByHost", EventTriggersHostState, T.EventTriggersSnapshotView>({
        field: "eventTriggersByHost", seqMap: seqs.triggers, key: hostId,
        run: () => orbitIpc.deleteEventTrigger(hostId, triggerId), onReady: toTriggersReady,
        successToast: "Trigger deleted", errorToastPrefix: "Trigger delete failed", rethrow: true, returnStaleResult: true,
      }))!;
    },

    async testEventTrigger(hostId: string, triggerId: string, sampleEventType: string, samplePayload: Record<string, unknown>): Promise<T.EventTriggerDelivery> {
      try {
        const delivery = await orbitIpc.testEventTrigger(hostId, triggerId, sampleEventType, samplePayload);
        setMapEntry<"eventTriggersByHost", EventTriggersHostState>("eventTriggersByHost", hostId, (prev) => {
          if (!prev) return null;
          const recentDeliveries = [delivery, ...prev.recentDeliveries.filter((d) => d.delivery_id !== delivery.delivery_id)].slice(0, 50);
          const triggers = delivery.status === "dispatched"
            ? prev.triggers.map((t) => t.trigger_id === triggerId ? { ...t, trigger_count: t.trigger_count + 1, last_triggered_at_ms: delivery.received_at_ms } : t)
            : prev.triggers;
          return { ...prev, triggers, recentDeliveries };
        });
        notifyToast(`${delivery.event_type}: ${delivery.status} · ${delivery.summary}`);
        return delivery;
      } catch (err) {
        notifyToast(`Trigger test failed: ${String(err)}`);
        throw err;
      }
    },

    loadFileDiagnostics: (hostId: string, cwd: string, path: string, silent = false): Promise<T.LspDiagnostic[]> =>
      !hostId || !cwd || cwd === "~" || !path ? Promise.resolve([]) : loadSeqRecord<"lspDiagnosticsByFile", LspDiagFileState, T.LspDiagnostic[]>({
        field: "lspDiagnosticsByFile", seqMap: seqs.lspDiag, key: fileCacheKey(hostId, cwd, path), lruLimit: MAX_LSP_DIAG, fallback: [],
        onStart: silent ? undefined : (prev) => ({ status: "loading", diagnostics: prev?.diagnostics ?? [] }),
        fetch: () => orbitIpc.lspGetDiagnostics(hostId, cwd, path),
        onReady: (diagnostics) => ({ status: "ready", diagnostics }),
        onError: (_, prev) => ({ status: "error", diagnostics: prev?.diagnostics ?? [] }),
      }),

    async gotoLspDefinition(hostId: string, cwd: string, path: string, line: number, col: number): Promise<T.LspLocation | null> {
      if (!hostId || !cwd || cwd === "~" || !path || line < 1 || col < 1) return null;
      const seq = ++nextLspGotoSeq;
      const originScopeKey = currentSidePanelScopeKey(getState());
      const isStale = () => {
        const cur = getState();
        return seq !== nextLspGotoSeq || !cur.sidePanelOpen || cur.selectedHostId !== hostId || (originScopeKey !== null && currentSidePanelScopeKey(cur) !== originScopeKey);
      };
      try {
        const first = (await orbitIpc.lspGotoDefinition({ hostId, cwd, path, line, col }))[0] ?? null;
        if (isStale()) return null;
        if (!first) { notifyToast("No definition found"); return null; }
        ctx.actions.openFileInSidePanel(first.path, {
          hostId, cwd, focusLine: first.line, focusEndLine: first.end_line > first.line ? first.end_line : null,
        });
        return first;
      } catch {
        if (!isStale()) notifyToast("No definition found");
        return null;
      }
    },

    // Goals & Monitors
    startGoalRun: (req: {
      hostId: string; agentId: string; objective: string; criteria?: string[]; verifyCommand?: string | null;
      maxIterations?: number | null; maxDurationSecs?: number | null; replaceExisting?: boolean; dispatchInitialPrompt?: boolean | null; silentToast?: boolean;
    }): Promise<T.GoalRunRecord | null> =>
      runHostReloadOp(req.hostId, async () => {
        const goal = await orbitIpc.startGoalRun(req);
        upsertGoalInHost(req.hostId, goal, false);
        return goal;
      }, () => (req.silentToast ? null : "Goal loop started"), "Failed to start goal"),

    updateGoalRun: (req: {
      hostId: string; goalId: string; objective?: string | null; criteria?: string[] | null;
      verifyCommand?: string | null; maxIterations?: number | null; maxDurationSecs?: number | null;
    }): Promise<T.GoalRunRecord | null> =>
      runHostReloadOp(req.hostId, async () => {
        const goal = await orbitIpc.updateGoalRun(req);
        upsertGoalInHost(req.hostId, goal, true);
        return goal;
      }, () => null, "Failed to update goal"),

    controlGoalRun: (hostId: string, goalId: string, action: T.GoalControlAction): Promise<T.GoalRunRecord | null> =>
      runHostReloadOp(hostId, async () => {
        const goal = await orbitIpc.controlGoalRun(hostId, goalId, action);
        upsertGoalInHost(hostId, goal, true);
        return goal;
      }, (g) => action === "pause" ? "Goal paused" : action === "resume" ? "Goal resumed" : action === "cancel" ? "Goal stopped" : g.status === "succeeded" ? "Goal verification passed" : "Verification completed", "Goal action failed"),

    openGoalEditDialog: (hostId: string, goal: T.GoalRunRecord): void => setState((s) => ({ ...s, goalEditDialogTarget: { hostId, goal } })),
    closeGoalEditDialog: (): void => setState((s) => (s.goalEditDialogTarget ? { ...s, goalEditDialogTarget: null } : s)),
    openGoalReplaceConfirm: (target: { hostId: string; agentId: string; currentGoal: T.GoalRunRecord; newObjective: string; onConfirm: () => Promise<void> }): void =>
      setState((s) => ({ ...s, goalReplaceConfirmTarget: target })),
    closeGoalReplaceConfirm: (): void => setState((s) => (s.goalReplaceConfirmTarget ? { ...s, goalReplaceConfirmTarget: null } : s)),

    startMonitorWatch: (req: { hostId: string; agentId: string; name: string; kind: T.MonitorKind; expiresInSecs?: number | null }): Promise<T.MonitorWatchRecord | null> =>
      runHostReloadOp(req.hostId, () => orbitIpc.startMonitorWatch(req), (m) => `Monitor started: ${m.name}`, "Failed to start monitor"),

    stopMonitorWatch: (hostId: string, monitorId: string): Promise<T.MonitorWatchRecord | null> =>
      runHostReloadOp(hostId, () => orbitIpc.stopMonitorWatch(hostId, monitorId), (m) => `Stopped monitor: ${m.name}`, "Failed to stop monitor"),

    async refreshGoalsAndMonitors(hostId: string): Promise<void> {
      if (!hostId) return;
      await Promise.all([
        orbitIpc.listGoalRuns(hostId).catch(() => []),
        orbitIpc.listMonitorWatches(hostId).catch(() => []),
        orbitIpc.listWorkflowRuns(hostId, true).catch(() => []),
      ]);
      await ctx.actions.reloadHostDetail(hostId, true);
    },

    // Managed Browser Sessions
    loadBrowserSessions: (hostId: string): Promise<T.BrowserSessionsSnapshotView | null> =>
      !hostId ? Promise.resolve(null) : loadSeqRecord<"browserByHost", BrowserHostState, T.BrowserSessionsSnapshotView | null>({
        field: "browserByHost", seqMap: seqs.browser, key: hostId, fallback: null,
        onStart: (prev) => ({ ...(prev ?? DEF_BROWSER), status: prev?.status === "ready" ? "ready" : "loading", error: null }),
        fetch: () => orbitIpc.listBrowserSessions(hostId),
        onReady: (snap, prev) => toBrowserReady(snap!, prev),
        onError: (err, prev) => ({ ...(prev ?? DEF_BROWSER), status: "error", busy: false, error: String(err) }),
      }),

    selectBrowserSession(hostId: string, sessionId: string | null) {
      if (hostId) setMapEntry<"browserByHost", BrowserHostState>("browserByHost", hostId, (prev) => (prev ? { ...prev, activeSessionId: sessionId } : null));
    },

    async createBrowserSession(req: {
      hostId: string; agentId?: string | null; initialUrl?: string | null; headless?: boolean | null;
      viewportWidth?: number | null; viewportHeight?: number | null; workspaceRoot?: string | null;
    }): Promise<T.BrowserSessionSummary | null> {
      if (!req.hostId) return null;
      nextSeq(seqs.browser, req.hostId);
      const session = await mutateSeqRecord<"browserByHost", BrowserHostState, T.BrowserSessionSummary>({
        field: "browserByHost", key: req.hostId, errorToastPrefix: "CDP session error",
        onStart: (prev) => ({ ...(prev ?? DEF_BROWSER), status: prev?.status ?? "loading", busy: true, error: null }),
        run: () => orbitIpc.createBrowserSession(req),
        onReady: (s, prev) => ({
          ...(prev ?? DEF_BROWSER), status: "ready",
          sessions: [s, ...(prev?.sessions ?? []).filter((x) => x.session_id !== s.session_id)],
          activeSessionId: s.session_id, busy: false, error: null,
        }),
        onError: (err, prev) => (prev ? { ...prev, busy: false, error: String(err) } : null),
      });
      if (session) void ctx.actions.executeBrowserAction(req.hostId, session.session_id, { kind: "screenshot", full_page: false });
      return session;
    },

    executeBrowserAction: (hostId: string, sessionId: string, action: T.BrowserActionRequest): Promise<T.BrowserActionResponseView | null> =>
      !hostId || !sessionId ? Promise.resolve(null) : mutateSeqRecord<"browserByHost", BrowserHostState, T.BrowserActionResponseView>({
        field: "browserByHost", key: hostId, errorToastPrefix: "",
        onStart: (prev) => (prev ? { ...prev, busy: true, error: null } : null),
        run: () => orbitIpc.executeBrowserAction({ hostId, sessionId, action }),
        onReady: (res, prev) => {
          if (!prev) return DEF_BROWSER;
          const existing = prev.sessions.find((x) => x.session_id === res.session.session_id);
          if (!existing) return { ...prev, busy: false };
          const merged: T.BrowserSessionSummary = {
            ...res.session,
            last_screenshot_base64: res.screenshot_base64 ?? res.session.last_screenshot_base64 ?? existing.last_screenshot_base64 ?? null,
          };
          const sessions = prev.sessions.map((x) => (x.session_id === merged.session_id ? merged : x));
          return {
            ...prev, status: "ready", sessions, activeSessionId: resolveBrowserActiveId(prev.activeSessionId, sessions),
            elementsBySession: { ...prev.elementsBySession, [merged.session_id]: res.elements },
            textExcerptBySession: {
              ...prev.textExcerptBySession,
              [merged.session_id]: res.text_excerpt !== undefined ? res.text_excerpt : (prev.textExcerptBySession[merged.session_id] ?? null),
            },
            busy: false, error: null,
          };
        },
        onError: (err, prev) => (prev ? { ...prev, busy: false, error: String(err) } : null),
      }),

    closeBrowserSession: (hostId: string, sessionId: string): Promise<T.BrowserSessionsSnapshotView | null> =>
      !hostId || !sessionId ? Promise.resolve(null) : mutateSeqRecord<"browserByHost", BrowserHostState, T.BrowserSessionsSnapshotView>({
        field: "browserByHost", seqMap: seqs.browser, key: hostId, successToast: "CDP session closed",
        errorToastPrefix: "Failed to close CDP session", returnStaleResult: true,
        onStart: (prev) => (prev ? { ...prev, busy: true, error: null } : null),
        run: () => orbitIpc.closeBrowserSession(hostId, sessionId),
        onReady: (snap, prev) => toBrowserReady(snap, prev, sessionId),
        onError: (err, prev) => (prev ? { ...prev, busy: false, error: String(err) } : null),
      }),

    updateBrowserPolicy: (hostId: string, policy: T.BrowserPolicyConfig): Promise<T.BrowserSessionsSnapshotView | null> =>
      !hostId ? Promise.resolve(null) : mutateSeqRecord<"browserByHost", BrowserHostState, T.BrowserSessionsSnapshotView>({
        field: "browserByHost", seqMap: seqs.browser, key: hostId, successToast: "Browser policy updated",
        errorToastPrefix: "Failed to update browser policy", returnStaleResult: true,
        run: () => orbitIpc.updateBrowserPolicy(hostId, policy),
        onReady: (snap, prev) => toBrowserReady(snap, prev),
      }),

    // Workflows, External MCP & Path Rules
    startBatchFanout: (req: {
      hostId: string; name: string; cwd: string; csvContent: string; promptTemplate: string;
      provider: T.ProviderKind; model?: string | null; mode: T.SessionMode; maxConcurrency?: number | null; isolatedWorktree?: boolean;
    }): Promise<T.WorkflowRunRecord | null> =>
      runHostReloadOp(req.hostId, () => orbitIpc.startBatchFanout(req), (r) => `Batch started: ${r.name}`, "Failed to start batch"),

    startDagWorkflow: (req: {
      hostId: string; name: string; cwd: string; steps: T.DagStepSpec[];
      defaultProvider: T.ProviderKind; defaultMode: T.SessionMode; maxConcurrency?: number | null;
    }): Promise<T.WorkflowRunRecord | null> =>
      runHostReloadOp(req.hostId, () => orbitIpc.startDagWorkflow(req), (r) => `DAG started: ${r.name}`, "Failed to start DAG"),

    startBestOfN: (req: {
      hostId: string; name: string; cwd: string; prompt: string;
      candidates: T.BestOfNCandidateSpec[]; mode: T.SessionMode; verifyCommand?: string | null;
    }): Promise<T.WorkflowRunRecord | null> =>
      runHostReloadOp(req.hostId, () => orbitIpc.startBestOfN(req), (r) => `Arena started: ${r.name}`, "Failed to start Arena"),

    cancelWorkflowRun: (hostId: string, runId: string): Promise<T.WorkflowRunRecord | null> =>
      runHostReloadOp(hostId, () => orbitIpc.cancelWorkflowRun(hostId, runId), (r) => `Canceled workflow: ${r.name}`, "Failed to cancel workflow"),

    selectBestOfNWinner: (hostId: string, runId: string, winnerStepId: string, applyToWorkspace = true): Promise<T.WorkflowRunRecord | null> =>
      runHostReloadOp(hostId, () => orbitIpc.selectBestOfNWinner(hostId, runId, winnerStepId, applyToWorkspace), () => (applyToWorkspace ? "Winner applied to workspace" : "Winner selected"), "Failed to apply winner"),

    async refreshWorkflowRuns(hostId: string): Promise<void> {
      if (!hostId) return;
      await orbitIpc.listWorkflowRuns(hostId, true).catch(() => []);
      await ctx.actions.reloadHostDetail(hostId, true);
    },

    refreshExternalMcpServers: (hostId: string, cwd?: string | null) => runMcpOp(hostId, () => orbitIpc.listExternalMcpServers(hostId, cwd)),
    upsertExternalMcpServer: (request: T.UpsertExternalMcpServerRequest) => runMcpOp(request.host_id, () => orbitIpc.upsertExternalMcpServer(request)),
    toggleExternalMcpServer: (hostId: string, serverId: string, enabled: boolean, cwd?: string | null) =>
      runMcpOp(hostId, () => orbitIpc.toggleExternalMcpServer(hostId, serverId, enabled, cwd)),
    deleteExternalMcpServer: (hostId: string, serverId: string, cwd?: string | null) =>
      runMcpOp(hostId, () => orbitIpc.deleteExternalMcpServer(hostId, serverId, cwd)),

    async probeExternalMcpServer(hostId: string, serverId: string, cwd?: string | null): Promise<T.McpProbeResult> {
      const result = await orbitIpc.probeExternalMcpServer(hostId, serverId, cwd);
      setMapEntry<"externalMcpServersByHost", T.ExternalMcpServerRecord[]>(
        "externalMcpServersByHost", hostId,
        (existing) => (existing ? existing.map((srv) => (srv.id === serverId ? { ...srv, last_probe: result } : srv)) : null),
      );
      return result;
    },

    async refreshPathRules(hostId: string, cwd: string): Promise<T.PathRulesSnapshotView | null> {
      if (!hostId || !cwd) return null;
      try {
        return await runPathRulesOp(hostId, cwd, () => orbitIpc.listPathRules(hostId, cwd));
      } catch {
        return null;
      }
    },

    upsertPathRule: (params: T.UpsertPathRuleParams) => runPathRulesOp(params.hostId, params.cwd, () => orbitIpc.upsertPathRule(params)),
    deletePathRule: (params: { hostId: string; cwd: string; path: string }) => runPathRulesOp(params.hostId, params.cwd, () => orbitIpc.deletePathRule(params)),
    matchPathRules: (params: { hostId: string; cwd: string; activePaths: string[]; manualRuleNames: string[] }): Promise<T.MatchedPathRulesView> =>
      orbitIpc.matchPathRules(params),
  };
}
