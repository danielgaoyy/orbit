/**
 * Pure helper utilities for remote host daemon upgrades:
 * - Combined wire + SSH fallback error reporting (never masking the root wire error).
 * - Multi-phase post-upgrade reconnect polling that accommodates relay-hosting nodes
 *   (`restart_relay=true`) while settling immediately once the target version is online.
 */

export const RECONNECT_FAST_POLL_ATTEMPTS = 10;
export const RECONNECT_FAST_POLL_MS = 1000;
export const RECONNECT_SLOW_POLL_ATTEMPTS = 18;
export const RECONNECT_SLOW_POLL_MS = 2000;
export const RECONNECT_TOTAL_ATTEMPTS =
  RECONNECT_FAST_POLL_ATTEMPTS + RECONNECT_SLOW_POLL_ATTEMPTS;

export function reconnectPollDelayMs(attemptIndex: number): number {
  return attemptIndex < RECONNECT_FAST_POLL_ATTEMPTS
    ? RECONNECT_FAST_POLL_MS
    : RECONNECT_SLOW_POLL_MS;
}

export function formatWireAndSshFallbackError(wireErr: unknown, sshErr: unknown): string {
  const toText = (err: unknown) =>
    err instanceof Error ? err.message.trim() : typeof err === "string" ? err.trim() : String(err);
  const wireMsg = toText(wireErr) || "unknown error";
  const sshMsg = toText(sshErr) || "unknown error";
  return `Wire upgrade failed (${wireMsg}); SSH fallback failed (${sshMsg})`;
}

export interface HostReconnectPollSnapshot {
  revision?: number;
  connectionState?: string;
  online: boolean;
  version: string | null;
}

export interface PollHostReconnectedVersionDeps {
  fromVersion: string | null;
  fromRevision?: number;
  targetVersion: string | null;
  compareSemver: (a: string, b: string) => number;
  triggerReconnect: () => Promise<void>;
  readHostSnapshot: () => Promise<HostReconnectPollSnapshot>;
  sleep: (ms: number) => Promise<void>;
  maxAttempts?: number;
}

export function singleFlightByHost<T>() {
  const pending = new Map<string, { hostId: string; requestedTarget: string | null; promise: Promise<T> }>();
  return {
    pending,
    run(host: string, task: () => Promise<T>, requestedTarget: string | null = null) {
      const existing = pending.get(host);
      if (existing) return existing.promise;
      const result = Promise.resolve().then(task).finally(() => pending.delete(host));
      pending.set(host, { hostId: host, requestedTarget, promise: result });
      return result;
    },
  };
}

export function installerStarted(done: boolean, progress: number) {
  return done || progress >= 0.95;
}

function validSemver(value: string) {
  const match = /^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-([a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*))?(?:\+[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*)?$/.exec(value);
  return !!match && !match[1]?.split(".").some(id => /^0\d+$/.test(id));
}

export function verifiedHostVersion(
  snapshot: HostReconnectPollSnapshot,
  target: string | null,
  compare: (a: string, b: string) => number,
): snapshot is { online: true; version: string } {
  return snapshot.online && !!snapshot.version &&
    validSemver(snapshot.version) &&
    (target === null || (validSemver(target) && compare(snapshot.version, target) >= 0));
}

export async function pollHostReconnectedVersion(
  deps: PollHostReconnectedVersionDeps,
): Promise<HostReconnectPollSnapshot> {
  const maxAttempts = deps.maxAttempts ?? RECONNECT_TOTAL_ATTEMPTS;
  await deps.triggerReconnect();
  let cooldownMs = 10_000;
  let baseline = deps.fromRevision;
  let latestVersion: string | null = null;
  let lastOnline = false;
  let fresh = false;

  for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
    try {
      const snap = await deps.readHostSnapshot();
      lastOnline = snap.online;
      latestVersion = snap.version;
      // Transport online can precede Welcome. Never reuse an offline
      // revision, even if it already carries the requested version.
      if (!snap.online && snap.revision != null) baseline = Math.max(baseline ?? 0, snap.revision);
      const advanced = baseline != null && snap.revision != null && snap.revision > baseline;
      const newer = snap.version && validSemver(snap.version) &&
        (!deps.fromVersion || deps.compareSemver(snap.version, deps.fromVersion) > 0);
      fresh = snap.online && Boolean(newer || (advanced && deps.targetVersion !== null));
      if (fresh && verifiedHostVersion(snap, deps.targetVersion, deps.compareSemver)) {
        return { online: true, version: snap.version };
      }
      // connectHost cancels any in-flight handshake. Only retry explicit failures.
      if (!snap.online && cooldownMs <= 0 &&
          ["disconnected", "offline", "error"].includes(snap.connectionState ?? "")) {
        cooldownMs = 10_000;
        try {
          await deps.triggerReconnect();
        } catch {
          // ignore transient reconnect nudge failure while relay/daemon restarts
        }
      }
    } catch {
      lastOnline = false;
      latestVersion = null;
    }

    if (attempt + 1 < maxAttempts) {
      const delay = reconnectPollDelayMs(attempt);
      await deps.sleep(delay);
      cooldownMs -= delay;
    }
  }

  if (!fresh &&
      verifiedHostVersion({ online: lastOnline, version: latestVersion }, deps.targetVersion, deps.compareSemver)) {
    return { online: false, version: latestVersion };
  }
  return { online: lastOnline, version: latestVersion };
}
