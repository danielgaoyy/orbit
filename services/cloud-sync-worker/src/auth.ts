import {
  constantTimeEqual,
  pkceS256Challenge,
  randomBase64Url,
  sha256Hex,
} from "./crypto.ts";
import { renderAuthResultPage } from "./html.ts";
import {
  type AuthenticatedSession,
  type AuthProvider,
  DEFAULT_SESSION_TTL_DAYS,
  type Env,
  LOGIN_FLOW_POLL_INTERVAL_SECS,
  LOGIN_FLOW_TTL_MS,
  SESSION_SLIDE_REFRESH_THRESHOLD_MS,
  SESSION_TOKEN_PREFIX,
  type UserProfileView,
  type UserRecord,
  type WorkerExecutionContextLike,
} from "./types.ts";

const DEFAULT_GITHUB_WEB_BASE = "https://github.com";
const DEFAULT_GITHUB_API_BASE = "https://api.github.com";
const DEFAULT_GOOGLE_AUTH_BASE = "https://accounts.google.com/o/oauth2/v2/auth";
const DEFAULT_GOOGLE_TOKEN_URL = "https://oauth2.googleapis.com/token";
const DEFAULT_GOOGLE_USERINFO_URL = "https://openidconnect.googleapis.com/v1/userinfo";
const USER_AGENT = "Orbit-CloudSync-Worker/1.0";

export function jsonResponse(
  data: unknown,
  status = 200,
  extraHeaders?: Record<string, string>,
): Response {
  const headers: Record<string, string> = {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    ...extraHeaders,
  };
  return new Response(JSON.stringify(data), { status, headers });
}

export function isProviderConfigured(env: Env, provider: AuthProvider): boolean {
  if (provider === "github") {
    return Boolean(env.GITHUB_CLIENT_ID?.trim() && env.GITHUB_CLIENT_SECRET?.trim());
  }
  return Boolean(env.GOOGLE_CLIENT_ID?.trim() && env.GOOGLE_CLIENT_SECRET?.trim());
}

export function parseAuthProvider(raw: unknown): AuthProvider | null {
  if (typeof raw !== "string") return null;
  const normalized = raw.trim().toLowerCase();
  if (normalized === "github" || normalized === "google") {
    return normalized;
  }
  return null;
}

export function sessionTtlMs(env: Env): number {
  const parsed = Number.parseInt(env.SESSION_TTL_DAYS ?? "", 10);
  const days = Number.isFinite(parsed) && parsed >= 30 && parsed <= 3650
    ? parsed
    : DEFAULT_SESSION_TTL_DAYS;
  return days * 24 * 60 * 60 * 1000;
}

export function resolvePublicOrigin(request: Request, env: Env): string {
  const override = env.PUBLIC_ORIGIN?.trim();
  if (override) {
    return override.replace(/\/+$/, "");
  }
  const url = new URL(request.url);
  return url.origin.replace(/\/+$/, "");
}

function userProfileView(user: UserRecord, providerOverride?: AuthProvider): UserProfileView {
  const provider: AuthProvider =
    providerOverride ?? (user.primary_provider === "google" ? "google" : "github");
  return {
    id: user.id,
    provider,
    login: user.login,
    name: user.name,
    avatar_url: user.avatar_url,
  };
}

export async function handleAuthStart(
  request: Request,
  env: Env,
  ctx: WorkerExecutionContextLike,
): Promise<Response> {
  let body: { provider?: unknown; device_label?: unknown } = {};
  try {
    const text = await request.text();
    if (text.trim().length > 0) {
      body = JSON.parse(text) as typeof body;
    }
  } catch {
    return jsonResponse({ error: "invalid_json", message: "Invalid JSON request body" }, 400);
  }

  const provider = parseAuthProvider(body.provider ?? "github");
  if (!provider) {
    return jsonResponse(
      { error: "unsupported_provider", message: "Supported providers are `github` and `google`" },
      400,
    );
  }
  if (!isProviderConfigured(env, provider)) {
    return jsonResponse(
      {
        error: "provider_not_configured",
        message: `${provider === "github" ? "GitHub" : "Google"} sign-in is not configured on this sync server yet.`,
      },
      503,
    );
  }

  const deviceLabel =
    typeof body.device_label === "string"
      ? body.device_label.trim().slice(0, 120) || null
      : null;

  const now = Date.now();
  const expiresAtMs = now + LOGIN_FLOW_TTL_MS;
  const flowId = randomBase64Url(24);
  const pollSecret = randomBase64Url(32);
  const oauthState = randomBase64Url(32);
  const pkceVerifier = provider === "google" ? randomBase64Url(32) : null;

  const [pollSecretHash, oauthStateHash] = await Promise.all([
    sha256Hex(pollSecret),
    sha256Hex(oauthState),
  ]);

  await env.DB.prepare(
    `INSERT INTO login_flows (
       flow_id, poll_secret_hash, oauth_state_hash, provider, pkce_verifier,
       device_label, status, created_at_ms, expires_at_ms
     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'pending', ?7, ?8)`,
  )
    .bind(
      flowId,
      pollSecretHash,
      oauthStateHash,
      provider,
      pkceVerifier,
      deviceLabel,
      now,
      expiresAtMs,
    )
    .run();

  // Opportunistically sweep expired login tickets in the background.
  ctx.waitUntil(
    env.DB.prepare("DELETE FROM login_flows WHERE expires_at_ms < ?1")
      .bind(now - 60 * 60 * 1000)
      .run()
      .catch(() => undefined),
  );

  const origin = resolvePublicOrigin(request, env);
  const authorizeUrl = `${origin}/v1/auth/authorize?state=${encodeURIComponent(oauthState)}`;

  return jsonResponse({
    flow_id: flowId,
    poll_secret: pollSecret,
    provider,
    authorize_url: authorizeUrl,
    expires_in_secs: Math.floor(LOGIN_FLOW_TTL_MS / 1000),
    interval_secs: LOGIN_FLOW_POLL_INTERVAL_SECS,
  });
}

interface LoginFlowRow {
  flow_id: string;
  poll_secret_hash: string;
  oauth_state_hash: string;
  provider: string;
  pkce_verifier: string | null;
  device_label: string | null;
  status: string;
  user_id: string | null;
  issued_session_token: string | null;
  error_message: string | null;
  expires_at_ms: number;
}

export async function handleAuthAuthorize(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const state = url.searchParams.get("state")?.trim() ?? "";
  if (!state) {
    return renderAuthResultPage({
      ok: false,
      title: "Invalid Sign-In Link",
      subtitle: "Missing sign-in state. Return to Orbit and start sign-in again.",
    });
  }

  const stateHash = await sha256Hex(state);
  const flow = await env.DB.prepare(
    `SELECT flow_id, provider, pkce_verifier, status, expires_at_ms
     FROM login_flows
     WHERE oauth_state_hash = ?1`,
  )
    .bind(stateHash)
    .first<Pick<LoginFlowRow, "flow_id" | "provider" | "pkce_verifier" | "status" | "expires_at_ms">>();

  if (!flow || flow.status !== "pending" || flow.expires_at_ms <= Date.now()) {
    return renderAuthResultPage({
      ok: false,
      title: "Sign-In Link Expired",
      subtitle: "This sign-in link has expired or was already used. Return to Orbit and try again.",
    });
  }

  const provider = parseAuthProvider(flow.provider);
  if (!provider || !isProviderConfigured(env, provider)) {
    return renderAuthResultPage({
      ok: false,
      title: "Provider Unavailable",
      subtitle: "This sign-in provider is not configured on the sync server.",
    });
  }

  const origin = resolvePublicOrigin(request, env);
  if (provider === "github") {
    const webBase = (env.GITHUB_WEB_BASE?.trim() || DEFAULT_GITHUB_WEB_BASE).replace(/\/+$/, "");
    const target = new URL(`${webBase}/login/oauth/authorize`);
    target.searchParams.set("client_id", env.GITHUB_CLIENT_ID!.trim());
    target.searchParams.set("redirect_uri", `${origin}/v1/auth/callback/github`);
    target.searchParams.set("scope", "read:user");
    target.searchParams.set("state", state);
    return Response.redirect(target.toString(), 302);
  }

  const googleAuthBase = (env.GOOGLE_AUTH_BASE?.trim() || DEFAULT_GOOGLE_AUTH_BASE).replace(
    /\/+$/,
    "",
  );
  const target = new URL(googleAuthBase);
  target.searchParams.set("client_id", env.GOOGLE_CLIENT_ID!.trim());
  target.searchParams.set("redirect_uri", `${origin}/v1/auth/callback/google`);
  target.searchParams.set("response_type", "code");
  target.searchParams.set("scope", "openid email profile");
  target.searchParams.set("state", state);
  target.searchParams.set("prompt", "select_account");
  if (flow.pkce_verifier) {
    target.searchParams.set("code_challenge", await pkceS256Challenge(flow.pkce_verifier));
    target.searchParams.set("code_challenge_method", "S256");
  }
  return Response.redirect(target.toString(), 302);
}

interface UpstreamIdentity {
  provider: AuthProvider;
  providerUserId: string;
  login: string;
  name: string | null;
  email: string | null;
  avatarUrl: string | null;
}

async function exchangeGitHubIdentity(
  code: string,
  redirectUri: string,
  env: Env,
  ctx: WorkerExecutionContextLike,
): Promise<UpstreamIdentity> {
  const clientId = env.GITHUB_CLIENT_ID!.trim();
  const clientSecret = env.GITHUB_CLIENT_SECRET!.trim();
  const webBase = (env.GITHUB_WEB_BASE?.trim() || DEFAULT_GITHUB_WEB_BASE).replace(/\/+$/, "");
  const apiBase = (env.GITHUB_API_BASE?.trim() || DEFAULT_GITHUB_API_BASE).replace(/\/+$/, "");

  const tokenResp = await fetch(`${webBase}/login/oauth/access_token`, {
    method: "POST",
    headers: {
      Accept: "application/json",
      "Content-Type": "application/x-www-form-urlencoded",
      "User-Agent": USER_AGENT,
    },
    body: new URLSearchParams({
      client_id: clientId,
      client_secret: clientSecret,
      code,
      redirect_uri: redirectUri,
    }),
  });

  if (!tokenResp.ok) {
    throw new Error(`GitHub token exchange failed (${tokenResp.status})`);
  }
  const tokenJson = (await tokenResp.json()) as {
    access_token?: string;
    error?: string;
    error_description?: string;
  };
  const accessToken = tokenJson.access_token?.trim();
  if (!accessToken) {
    throw new Error(tokenJson.error_description || tokenJson.error || "GitHub returned no token");
  }

  const userResp = await fetch(`${apiBase}/user`, {
    headers: {
      Authorization: `Bearer ${accessToken}`,
      Accept: "application/vnd.github+json",
      "X-GitHub-Api-Version": "2022-11-28",
      "User-Agent": USER_AGENT,
    },
  });

  // Immediately revoke the single-use GitHub token in the background so Orbit consumes
  // zero GitHub OAuth slots regardless of how many devices sign in.
  const basicAuth = btoa(`${clientId}:${clientSecret}`);
  ctx.waitUntil(
    fetch(`${apiBase}/applications/${encodeURIComponent(clientId)}/token`, {
      method: "DELETE",
      headers: {
        Authorization: `Basic ${basicAuth}`,
        Accept: "application/vnd.github+json",
        "Content-Type": "application/json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": USER_AGENT,
      },
      body: JSON.stringify({ access_token: accessToken }),
    }).catch(() => undefined),
  );

  if (!userResp.ok) {
    throw new Error(`GitHub profile lookup failed (${userResp.status})`);
  }
  const profile = (await userResp.json()) as {
    id?: number | string;
    login?: string;
    name?: string | null;
    email?: string | null;
    avatar_url?: string | null;
  };
  const providerUserId = profile.id !== undefined ? String(profile.id).trim() : "";
  const login = profile.login?.trim() ?? "";
  if (!providerUserId || !login) {
    throw new Error("GitHub profile missing id or login");
  }

  return {
    provider: "github",
    providerUserId,
    login,
    name: profile.name?.trim() || null,
    email: profile.email?.trim() || null,
    avatarUrl: profile.avatar_url?.trim() || null,
  };
}

async function exchangeGoogleIdentity(
  code: string,
  redirectUri: string,
  pkceVerifier: string | null,
  env: Env,
): Promise<UpstreamIdentity> {
  const clientId = env.GOOGLE_CLIENT_ID!.trim();
  const clientSecret = env.GOOGLE_CLIENT_SECRET!.trim();
  const tokenUrl = env.GOOGLE_TOKEN_URL?.trim() || DEFAULT_GOOGLE_TOKEN_URL;
  const userinfoUrl = env.GOOGLE_USERINFO_URL?.trim() || DEFAULT_GOOGLE_USERINFO_URL;

  const form = new URLSearchParams({
    client_id: clientId,
    client_secret: clientSecret,
    code,
    redirect_uri: redirectUri,
    grant_type: "authorization_code",
  });
  if (pkceVerifier) {
    form.set("code_verifier", pkceVerifier);
  }

  const tokenResp = await fetch(tokenUrl, {
    method: "POST",
    headers: {
      Accept: "application/json",
      "Content-Type": "application/x-www-form-urlencoded",
      "User-Agent": USER_AGENT,
    },
    body: form,
  });

  if (!tokenResp.ok) {
    throw new Error(`Google token exchange failed (${tokenResp.status})`);
  }
  const tokenJson = (await tokenResp.json()) as {
    access_token?: string;
    error?: string;
    error_description?: string;
  };
  const accessToken = tokenJson.access_token?.trim();
  if (!accessToken) {
    throw new Error(tokenJson.error_description || tokenJson.error || "Google returned no token");
  }

  const userResp = await fetch(userinfoUrl, {
    headers: {
      Authorization: `Bearer ${accessToken}`,
      Accept: "application/json",
      "User-Agent": USER_AGENT,
    },
  });
  if (!userResp.ok) {
    throw new Error(`Google profile lookup failed (${userResp.status})`);
  }
  const profile = (await userResp.json()) as {
    sub?: string;
    email?: string | null;
    name?: string | null;
    picture?: string | null;
  };
  const sub = profile.sub?.trim() ?? "";
  if (!sub) {
    throw new Error("Google profile missing subject identifier");
  }
  const email = profile.email?.trim() || null;
  const login = email || `google-${sub.slice(0, 12)}`;

  return {
    provider: "google",
    providerUserId: sub,
    login,
    name: profile.name?.trim() || null,
    email,
    avatarUrl: profile.picture?.trim() || null,
  };
}

async function upsertUserForIdentity(env: Env, identity: UpstreamIdentity): Promise<UserRecord> {
  const now = Date.now();
  const existing = await env.DB.prepare(
    `SELECT u.id, u.primary_provider, u.login, u.name, u.email, u.avatar_url, u.created_at_ms, u.updated_at_ms
     FROM user_identities ui
     JOIN users u ON u.id = ui.user_id
     WHERE ui.provider = ?1 AND ui.provider_user_id = ?2`,
  )
    .bind(identity.provider, identity.providerUserId)
    .first<UserRecord>();

  if (existing) {
    await env.DB.prepare(
      `UPDATE users
       SET login = ?1, name = ?2, email = ?3, avatar_url = ?4, updated_at_ms = ?5
       WHERE id = ?6`,
    )
      .bind(identity.login, identity.name, identity.email, identity.avatarUrl, now, existing.id)
      .run();
    await env.DB.prepare(
      `UPDATE user_identities
       SET provider_login = ?1, provider_email = ?2
       WHERE provider = ?3 AND provider_user_id = ?4`,
    )
      .bind(identity.login, identity.email, identity.provider, identity.providerUserId)
      .run();
    return {
      ...existing,
      login: identity.login,
      name: identity.name,
      email: identity.email,
      avatar_url: identity.avatarUrl,
      updated_at_ms: now,
    };
  }

  const userId = `usr_${randomBase64Url(18)}`;
  await env.DB.prepare(
    `INSERT INTO users (id, primary_provider, login, name, email, avatar_url, created_at_ms, updated_at_ms)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)`,
  )
    .bind(
      userId,
      identity.provider,
      identity.login,
      identity.name,
      identity.email,
      identity.avatarUrl,
      now,
      now,
    )
    .run();

  await env.DB.prepare(
    `INSERT INTO user_identities (provider, provider_user_id, user_id, provider_login, provider_email, created_at_ms)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6)`,
  )
    .bind(
      identity.provider,
      identity.providerUserId,
      userId,
      identity.login,
      identity.email,
      now,
    )
    .run();

  return {
    id: userId,
    primary_provider: identity.provider,
    login: identity.login,
    name: identity.name,
    email: identity.email,
    avatar_url: identity.avatarUrl,
    created_at_ms: now,
    updated_at_ms: now,
  };
}

export async function handleAuthCallback(
  provider: AuthProvider,
  request: Request,
  env: Env,
  ctx: WorkerExecutionContextLike,
): Promise<Response> {
  const url = new URL(request.url);
  const state = url.searchParams.get("state")?.trim() ?? "";
  const code = url.searchParams.get("code")?.trim() ?? "";
  const oauthError = url.searchParams.get("error")?.trim() ?? "";
  const oauthErrorDesc = url.searchParams.get("error_description")?.trim() ?? "";

  if (!state) {
    return renderAuthResultPage({
      ok: false,
      title: "Sign-In Failed",
      subtitle: "Missing OAuth state parameter. Return to Orbit and try again.",
    });
  }

  const stateHash = await sha256Hex(state);
  const flow = await env.DB.prepare(
    `SELECT flow_id, provider, pkce_verifier, device_label, status, expires_at_ms
     FROM login_flows
     WHERE oauth_state_hash = ?1`,
  )
    .bind(stateHash)
    .first<
      Pick<
        LoginFlowRow,
        "flow_id" | "provider" | "pkce_verifier" | "device_label" | "status" | "expires_at_ms"
      >
    >();

  if (!flow || flow.provider !== provider || flow.status !== "pending") {
    return renderAuthResultPage({
      ok: false,
      title: "Sign-In Link Invalid",
      subtitle: "This sign-in session was already completed or is no longer valid.",
    });
  }

  const now = Date.now();
  if (flow.expires_at_ms <= now) {
    await env.DB.prepare("UPDATE login_flows SET status = 'expired' WHERE flow_id = ?1")
      .bind(flow.flow_id)
      .run();
    return renderAuthResultPage({
      ok: false,
      title: "Sign-In Expired",
      subtitle: "The sign-in request timed out. Return to Orbit and click Sign In again.",
    });
  }

  if (oauthError) {
    const msg = oauthErrorDesc || oauthError;
    await env.DB.prepare(
      "UPDATE login_flows SET status = 'denied', error_message = ?1 WHERE flow_id = ?2 AND status = 'pending'",
    )
      .bind(msg.slice(0, 240), flow.flow_id)
      .run();
    return renderAuthResultPage({
      ok: false,
      title: "Sign-In Cancelled",
      subtitle: "You can close this tab and return to Orbit anytime.",
    });
  }

  if (!code) {
    return renderAuthResultPage({
      ok: false,
      title: "Sign-In Incomplete",
      subtitle: "Missing authorization code from provider. Return to Orbit and try again.",
    });
  }

  const origin = resolvePublicOrigin(request, env);
  const redirectUri = `${origin}/v1/auth/callback/${provider}`;

  try {
    const identity =
      provider === "github"
        ? await exchangeGitHubIdentity(code, redirectUri, env, ctx)
        : await exchangeGoogleIdentity(code, redirectUri, flow.pkce_verifier, env);

    const user = await upsertUserForIdentity(env, identity);
    const sessionToken = `${SESSION_TOKEN_PREFIX}${randomBase64Url(48)}`;
    const tokenHash = await sha256Hex(sessionToken);
    const expiresAtMs = now + sessionTtlMs(env);

    await env.DB.prepare(
      `INSERT INTO sessions (token_hash, user_id, auth_provider, device_label, created_at_ms, last_used_at_ms, expires_at_ms)
       VALUES (?1, ?2, ?3, ?4, ?5, ?5, ?6)`,
    )
      .bind(tokenHash, user.id, provider, flow.device_label, now, expiresAtMs)
      .run();

    const updated = await env.DB.prepare(
      `UPDATE login_flows
       SET status = 'authorized', user_id = ?1, issued_session_token = ?2, pkce_verifier = NULL
       WHERE flow_id = ?3 AND status = 'pending'`,
    )
      .bind(user.id, sessionToken, flow.flow_id)
      .run();

    if ((updated.meta?.changes ?? 0) === 0) {
      // Defensive cleanup if two callbacks raced.
      await env.DB.prepare("UPDATE sessions SET revoked_at_ms = ?1 WHERE token_hash = ?2")
        .bind(now, tokenHash)
        .run();
      return renderAuthResultPage({
        ok: false,
        title: "Sign-In Already Completed",
        subtitle: "Return to Orbit — your session is ready.",
      });
    }

    const displayHandle = provider === "github" ? `@${user.login}` : user.login;
    return renderAuthResultPage({
      ok: true,
      title: "Signed in to Orbit",
      subtitle: "You can close this tab and return to Orbit. Your fleet is syncing automatically.",
      accountLabel: displayHandle,
    });
  } catch (err) {
    const errMsg = err instanceof Error ? err.message : "Authentication failed";
    await env.DB.prepare(
      "UPDATE login_flows SET status = 'denied', error_message = ?1 WHERE flow_id = ?2 AND status = 'pending'",
    )
      .bind(errMsg.slice(0, 240), flow.flow_id)
      .run();
    return renderAuthResultPage({
      ok: false,
      title: "Sign-In Failed",
      subtitle: "Could not verify your account with the sign-in provider. Return to Orbit and try again.",
    });
  }
}

export async function handleAuthPoll(request: Request, env: Env): Promise<Response> {
  let body: { flow_id?: unknown; poll_secret?: unknown } = {};
  try {
    body = (await request.json()) as typeof body;
  } catch {
    return jsonResponse({ error: "invalid_json", message: "Invalid JSON request body" }, 400);
  }

  const flowId = typeof body.flow_id === "string" ? body.flow_id.trim() : "";
  const pollSecret = typeof body.poll_secret === "string" ? body.poll_secret.trim() : "";
  if (!flowId || !pollSecret) {
    return jsonResponse(
      { error: "missing_parameters", message: "Both `flow_id` and `poll_secret` are required" },
      400,
    );
  }

  const flow = await env.DB.prepare(
    `SELECT flow_id, poll_secret_hash, provider, status, user_id, issued_session_token, error_message, expires_at_ms
     FROM login_flows
     WHERE flow_id = ?1`,
  )
    .bind(flowId)
    .first<
      Pick<
        LoginFlowRow,
        | "flow_id"
        | "poll_secret_hash"
        | "provider"
        | "status"
        | "user_id"
        | "issued_session_token"
        | "error_message"
        | "expires_at_ms"
      >
    >();

  if (!flow) {
    return jsonResponse({ status: "expired", error: "Sign-in session expired — please start again." });
  }

  const providedHash = await sha256Hex(pollSecret);
  if (!constantTimeEqual(providedHash, flow.poll_secret_hash)) {
    return jsonResponse({ error: "unauthorized", message: "Invalid poll secret" }, 401);
  }

  const now = Date.now();
  if (flow.status === "pending") {
    if (flow.expires_at_ms <= now) {
      await env.DB.prepare("UPDATE login_flows SET status = 'expired' WHERE flow_id = ?1")
        .bind(flowId)
        .run();
      return jsonResponse({
        status: "expired",
        error: "Sign-in timed out — please start again.",
      });
    }
    return jsonResponse({ status: "pending", interval_secs: LOGIN_FLOW_POLL_INTERVAL_SECS });
  }

  if (flow.status === "denied") {
    return jsonResponse({
      status: "denied",
      error: flow.error_message || "Sign-in was cancelled.",
    });
  }

  if (flow.status === "expired" || flow.status === "consumed") {
    return jsonResponse({
      status: "expired",
      error: "Sign-in session expired or already claimed — please start again.",
    });
  }

  if (flow.status === "authorized" && flow.issued_session_token && flow.user_id) {
    // Strictly one-time claim: clear `issued_session_token` atomically before returning it.
    const claimed = await env.DB.prepare(
      `UPDATE login_flows
       SET status = 'consumed', issued_session_token = NULL
       WHERE flow_id = ?1 AND status = 'authorized'`,
    )
      .bind(flowId)
      .run();

    if ((claimed.meta?.changes ?? 0) === 0) {
      return jsonResponse({
        status: "expired",
        error: "Sign-in session already claimed — please start again.",
      });
    }

    const user = await env.DB.prepare(
      `SELECT id, primary_provider, login, name, email, avatar_url, created_at_ms, updated_at_ms
       FROM users WHERE id = ?1`,
    )
      .bind(flow.user_id)
      .first<UserRecord>();

    if (!user) {
      return jsonResponse({ error: "user_not_found", message: "User record missing" }, 500);
    }

    const provider = parseAuthProvider(flow.provider) ?? "github";
    return jsonResponse({
      status: "authorized",
      session_token: flow.issued_session_token,
      user: userProfileView(user, provider),
    });
  }

  return jsonResponse({
    status: "expired",
    error: "Sign-in session is no longer valid — please start again.",
  });
}

export async function authenticateBearer(
  request: Request,
  env: Env,
  ctx: WorkerExecutionContextLike,
): Promise<AuthenticatedSession | null> {
  const header = request.headers.get("Authorization")?.trim() ?? "";
  if (!header.toLowerCase().startsWith("bearer ")) {
    return null;
  }
  const token = header.slice(7).trim();
  if (!token.startsWith(SESSION_TOKEN_PREFIX) || token.length < SESSION_TOKEN_PREFIX.length + 16) {
    return null;
  }

  const tokenHash = await sha256Hex(token);
  const now = Date.now();
  const row = await env.DB.prepare(
    `SELECT
       s.token_hash, s.user_id, s.auth_provider, s.last_used_at_ms, s.expires_at_ms, s.revoked_at_ms,
       u.id, u.primary_provider, u.login, u.name, u.email, u.avatar_url, u.created_at_ms, u.updated_at_ms
     FROM sessions s
     JOIN users u ON u.id = s.user_id
     WHERE s.token_hash = ?1`,
  )
    .bind(tokenHash)
    .first<
      UserRecord & {
        token_hash: string;
        user_id: string;
        auth_provider: string;
        last_used_at_ms: number;
        expires_at_ms: number;
        revoked_at_ms: number | null;
      }
    >();

  if (!row || row.revoked_at_ms !== null || row.expires_at_ms <= now) {
    return null;
  }

  // Sliding 365-day session window: extend silently at most once per 24 hours so active devices
  // stay signed in indefinitely without causing write amplification on ETag polls.
  if (now - row.last_used_at_ms >= SESSION_SLIDE_REFRESH_THRESHOLD_MS) {
    const nextExpires = now + sessionTtlMs(env);
    ctx.waitUntil(
      env.DB.prepare(
        "UPDATE sessions SET last_used_at_ms = ?1, expires_at_ms = ?2 WHERE token_hash = ?3 AND revoked_at_ms IS NULL",
      )
        .bind(now, nextExpires, tokenHash)
        .run()
        .catch(() => undefined),
    );
  }

  const authProvider = parseAuthProvider(row.auth_provider) ?? "github";
  return {
    tokenHash: row.token_hash,
    userId: row.user_id,
    authProvider,
    expiresAtMs: row.expires_at_ms,
    lastUsedAtMs: row.last_used_at_ms,
    user: {
      id: row.id,
      primary_provider: row.primary_provider,
      login: row.login,
      name: row.name,
      email: row.email,
      avatar_url: row.avatar_url,
      created_at_ms: row.created_at_ms,
      updated_at_ms: row.updated_at_ms,
    },
  };
}

export async function handleGetMe(session: AuthenticatedSession): Promise<Response> {
  return jsonResponse({
    ...userProfileView(session.user, session.authProvider),
    session_expires_at_ms: session.expiresAtMs,
  });
}

export async function handleLogout(
  request: Request,
  env: Env,
  session: AuthenticatedSession,
): Promise<Response> {
  let allDevices = false;
  try {
    const text = await request.text();
    if (text.trim().length > 0) {
      const parsed = JSON.parse(text) as { all_devices?: unknown };
      allDevices = parsed.all_devices === true;
    }
  } catch {
    // Default to single-device logout on empty/non-JSON bodies.
  }

  const now = Date.now();
  if (allDevices) {
    await env.DB.prepare(
      "UPDATE sessions SET revoked_at_ms = ?1 WHERE user_id = ?2 AND revoked_at_ms IS NULL",
    )
      .bind(now, session.userId)
      .run();
  } else {
    await env.DB.prepare(
      "UPDATE sessions SET revoked_at_ms = ?1 WHERE token_hash = ?2 AND revoked_at_ms IS NULL",
    )
      .bind(now, session.tokenHash)
      .run();
  }

  return jsonResponse({ ok: true, revoked_all_devices: allDevices });
}
