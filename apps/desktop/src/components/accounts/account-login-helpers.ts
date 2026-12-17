import type { AccountLoginSession } from "../../lib/ipc/types.ts";

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1", "[::1]"]);

/**
 * Detect whether an HTTPS OAuth authorize URL redirects back to a local loopback callback
 * (`http://127.0.0.1:<port><path>` or `http://localhost:<port><path>`).
 */
export function hasLoopbackOAuthCallback(authUrl: string | null | undefined): boolean {
  const raw = authUrl?.trim();
  if (!raw) return false;
  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    return false;
  }
  if (parsed.protocol !== "https:") return false;

  for (const key of ["redirect_uri", "callback_url"] as const) {
    const candidate = parsed.searchParams.get(key)?.trim();
    if (!candidate) continue;
    let cb: URL;
    try {
      cb = new URL(candidate);
    } catch {
      continue;
    }
    if (cb.protocol !== "http:") continue;
    if (!LOOPBACK_HOSTS.has(cb.hostname.toLowerCase())) continue;
    const port = Number(cb.port);
    if (!Number.isInteger(port) || port < 1024 || port > 65535) continue;
    if (!cb.pathname || !cb.pathname.startsWith("/")) continue;
    return true;
  }
  return false;
}

/**
 * True when a remote host login uses a loopback OAuth callback AND no automatic local loopback
 * relay is active (for example in Orbit Web or when the local port could not be bound), so the
 * user must copy the redirected localhost URL from their browser and paste it manually.
 */
export function isRemoteLoopbackManualFallback(
  session: Pick<AccountLoginSession, "auth_url" | "needs_code_input"> | null | undefined,
  isLocalHost: boolean,
): boolean {
  return Boolean(
    !isLocalHost &&
      session?.needs_code_input &&
      hasLoopbackOAuthCallback(session.auth_url),
  );
}

/**
 * Decide whether `AccountLoginDialog` should auto-open the system browser when `auth_url` arrives.
 * Manual remote loopback paste fallbacks wait for an explicit button click so the user sees why
 * the browser redirect to 127.0.0.1 will appear refused before navigating there.
 */
export function shouldAutoOpenLoginUrl(
  session: Pick<AccountLoginSession, "auth_url" | "needs_code_input"> | null | undefined,
  isLocalHost: boolean,
): boolean {
  if (!session?.auth_url) return false;
  return !isRemoteLoopbackManualFallback(session, isLocalHost);
}
