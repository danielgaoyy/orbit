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
  online: boolean;
  version: string | null;
}

export interface PollHostReconnectedVersionDeps {
  fromVersion: string | null;
  targetVersion: string | null;
  compareSemver: (a: string, b: string) => number;
  triggerReconnect: () => Promise<void>;
  readHostSnapshot: () => Promise<HostReconnectPollSnapshot>;
  sleep: (ms: number) => Promise<void>;
  maxAttempts?: number;
}

export function verifiedHostVersion(
  snapshot: HostReconnectPollSnapshot,
  target: string | null,
  compare: (a: string, b: string) => number,
): snapshot is { online: true; version: string } {
  return snapshot.online && !!snapshot.version &&
    /^\d+\.\d+\.\d+(?:-[\w.-]+)?(?:\+[\w.-]+)?$/.test(snapshot.version) &&
    (!target || compare(snapshot.version, target) >= 0);
}

export async function pollHostReconnectedVersion(
  deps: PollHostReconnectedVersionDeps,
): Promise<HostReconnectPollSnapshot> {
  const maxAttempts = deps.maxAttempts ?? RECONNECT_TOTAL_ATTEMPTS;
  try {
    await deps.triggerReconnect();
  } catch {
    // best-effort initial reconnect nudge
  }

  let latestVersion: string | null = null;
  let lastOnline = false;

  for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
    try {
      const snap = await deps.readHostSnapshot();
      lastOnline = snap.online;
      latestVersion = snap.version;
      if (verifiedHostVersion(snap, deps.targetVersion, deps.compareSemver)) {
        return { online: true, version: snap.version };
      }
      if (!snap.online && attempt > 0 && attempt % 3 === 0) {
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
      await deps.sleep(reconnectPollDelayMs(attempt));
    }
  }

  return { online: lastOnline, version: latestVersion };
}
