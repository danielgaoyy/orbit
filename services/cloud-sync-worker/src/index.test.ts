import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { sha256Hex, randomBase64Url } from "./crypto.ts";
import { handleRequest } from "./index.ts";
import type {
  D1DatabaseLike,
  D1PreparedStatementLike,
  Env,
  WorkerExecutionContextLike,
} from "./types.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const MIGRATION_SQL = fs.readFileSync(
  path.resolve(__dirname, "../migrations/0001_init.sql"),
  "utf8",
);

class SqliteD1Adapter implements D1DatabaseLike {
  readonly db: DatabaseSync;

  constructor() {
    this.db = new DatabaseSync(":memory:");
    this.db.exec("PRAGMA foreign_keys = ON;");
    this.db.exec(MIGRATION_SQL);
    this.db.exec(fs.readFileSync(path.resolve(__dirname, "../migrations/0002_relay_routes.sql"), "utf8"));
  }

  prepare(query: string): D1PreparedStatementLike {
    const db = this.db;
    const makeStmt = (params: unknown[]): D1PreparedStatementLike => ({
      bind(...values: unknown[]) {
        return makeStmt(values);
      },
      async first<T = Record<string, unknown>>(colName?: string): Promise<T | null> {
        const stmt = db.prepare(query);
        const row = stmt.get(...(params as never[])) as Record<string, unknown> | undefined;
        if (!row) return null;
        if (colName) {
          return (row[colName] as T) ?? null;
        }
        return row as T;
      },
      async run() {
        const stmt = db.prepare(query);
        const info = stmt.run(...(params as never[]));
        return { success: true, meta: { changes: Number(info.changes ?? 0) } };
      },
      async all<T = Record<string, unknown>>() {
        const stmt = db.prepare(query);
        const results = stmt.all(...(params as never[])) as T[];
        return { results };
      },
    });
    return makeStmt([]);
  }
}

function makeCtx(): { ctx: WorkerExecutionContextLike; drain: () => Promise<void> } {
  const pending: Promise<unknown>[] = [];
  return {
    ctx: {
      waitUntil(promise: Promise<unknown>) {
        pending.push(promise);
      },
    },
    async drain() {
      await Promise.all(pending.splice(0, pending.length));
    },
  };
}

function makeEnv(db: SqliteD1Adapter): Env {
  return {
    DB: db,
    PUBLIC_ORIGIN: "https://orbit-sync.example.workers.dev",
    SESSION_TTL_DAYS: "365",
    GITHUB_CLIENT_ID: "gh-client-123",
    GITHUB_CLIENT_SECRET: "gh-secret-456",
    GOOGLE_CLIENT_ID: "google-client-789",
    GOOGLE_CLIENT_SECRET: "google-secret-abc",
  };
}

const SAMPLE_ENVELOPE = {
  format: "orbit-cloud-vault/v1",
  cipher: "aes-256-gcm",
  kdf: "argon2id",
  kdf_params: { m_cost_kib: 19456, t_cost: 2, p_cost: 1 },
  salt_b64: "c2FsdA",
  nonce_b64: "bm9uY2UxMjM0NTY",
  ciphertext_b64: "Y2lwaGVydGV4dA",
  updated_at_ms: 1700000000000,
};

const SAMPLE_AUTO_KEY = {
  format: "orbit-auto-unlock-key-v1",
  version: 1,
  key_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  salt_b64: "c2FsdA",
  updated_at_ms: 1700000000000,
};

test("health endpoint advertises configured providers", async () => {
  const db = new SqliteD1Adapter();
  const env = makeEnv(db);
  const { ctx } = makeCtx();

  const resp = await handleRequest(
    new Request("https://orbit-sync.example.workers.dev/v1/health"),
    env,
    ctx,
  );
  assert.equal(resp.status, 200);
  const body = (await resp.json()) as {
    ok: boolean;
    providers: { github: boolean; google: boolean };
  };
  assert.equal(body.ok, true);
  assert.deepEqual(body.providers, { github: true, google: true });
});

test("GitHub OAuth login issues 1-year multi-device sessions, revokes upstream GitHub token, and syncs E2EE vault with ETag 304", async () => {
  const db = new SqliteD1Adapter();
  const env = makeEnv(db);
  const { ctx, drain } = makeCtx();

  const revokedTokens: string[] = [];
  const originalFetch = globalThis.fetch;
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://github.com/login/oauth/access_token") {
      return new Response(JSON.stringify({ access_token: "gho_oneshot_999" }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }
    if (url === "https://api.github.com/user") {
      return new Response(
        JSON.stringify({
          id: 4242,
          login: "danielgaoyy",
          name: "Daniel Gao",
          avatar_url: "https://avatars.githubusercontent.com/u/4242",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.startsWith("https://api.github.com/applications/gh-client-123/token") && init?.method === "DELETE") {
      revokedTokens.push(String(init.body ?? ""));
      return new Response(null, { status: 204 });
    }
    throw new Error(`Unexpected fetch URL in test: ${url}`);
  }) as typeof fetch;

  try {
    // Sign in 12 independent devices for the SAME GitHub user — zero evictions!
    const tokens: string[] = [];
    for (let i = 0; i < 12; i += 1) {
      const startResp = await handleRequest(
        new Request("https://orbit-sync.example.workers.dev/v1/auth/start", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ provider: "github", device_label: `device-${i}` }),
        }),
        env,
        ctx,
      );
      assert.equal(startResp.status, 200);
      const started = (await startResp.json()) as {
        flow_id: string;
        poll_secret: string;
        authorize_url: string;
        provider: string;
      };
      assert.equal(started.provider, "github");

      // Poll before browser callback -> pending
      const pendingResp = await handleRequest(
        new Request("https://orbit-sync.example.workers.dev/v1/auth/poll", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ flow_id: started.flow_id, poll_secret: started.poll_secret }),
        }),
        env,
        ctx,
      );
      assert.equal(((await pendingResp.json()) as { status: string }).status, "pending");

      // Authorize redirects cleanly to GitHub with ONLY `read:user`
      const authzResp = await handleRequest(new Request(started.authorize_url), env, ctx);
      assert.equal(authzResp.status, 302);
      const ghLocation = new URL(authzResp.headers.get("Location")!);
      assert.equal(ghLocation.origin, "https://github.com");
      assert.equal(ghLocation.searchParams.get("scope"), "read:user");
      const state = ghLocation.searchParams.get("state")!;

      // Simulate GitHub callback
      const cbResp = await handleRequest(
        new Request(
          `https://orbit-sync.example.workers.dev/v1/auth/callback/github?code=code_${i}&state=${encodeURIComponent(state)}`,
        ),
        env,
        ctx,
      );
      assert.equal(cbResp.status, 200);
      assert.match(await cbResp.text(), /Signed in to Orbit/);
      await drain();

      // Wrong poll_secret is rejected with 401
      const badPoll = await handleRequest(
        new Request("https://orbit-sync.example.workers.dev/v1/auth/poll", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ flow_id: started.flow_id, poll_secret: "wrong-secret" }),
        }),
        env,
        ctx,
      );
      assert.equal(badPoll.status, 401);

      // Correct poll claims the session token ONCE
      const claimResp = await handleRequest(
        new Request("https://orbit-sync.example.workers.dev/v1/auth/poll", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ flow_id: started.flow_id, poll_secret: started.poll_secret }),
        }),
        env,
        ctx,
      );
      const claimed = (await claimResp.json()) as {
        status: string;
        session_token: string;
        user: { login: string; provider: string };
      };
      assert.equal(claimed.status, "authorized");
      assert.ok(claimed.session_token.startsWith("orb_v1_"));
      assert.equal(claimed.user.login, "danielgaoyy");
      assert.equal(claimed.user.provider, "github");
      tokens.push(claimed.session_token);

      // Replay poll is rejected (one-time claim)
      const replayResp = await handleRequest(
        new Request("https://orbit-sync.example.workers.dev/v1/auth/poll", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ flow_id: started.flow_id, poll_secret: started.poll_secret }),
        }),
        env,
        ctx,
      );
      assert.equal(((await replayResp.json()) as { status: string }).status, "expired");
    }

    assert.equal(revokedTokens.length, 12);

    // ALL 12 devices remain simultaneously valid (no 10-token cap!)
    for (const tok of tokens) {
      const meResp = await handleRequest(
        new Request("https://orbit-sync.example.workers.dev/v1/me", {
          headers: { Authorization: `Bearer ${tok}` },
        }),
        env,
        ctx,
      );
      assert.equal(meResp.status, 200);
      const me = (await meResp.json()) as { login: string; session_expires_at_ms: number };
      assert.equal(me.login, "danielgaoyy");
      assert.ok(me.session_expires_at_ms > Date.now() + 360 * 24 * 60 * 60 * 1000);
    }

    // Device 0 uploads encrypted vault + auto-unlock key
    const putVaultResp = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/vault", {
        method: "PUT",
        headers: {
          Authorization: `Bearer ${tokens[0]}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ envelope: SAMPLE_ENVELOPE, revision: 1 }),
      }),
      env,
      ctx,
    );
    assert.equal(putVaultResp.status, 200);
    const putVault = (await putVaultResp.json()) as { revision: number; etag: string };
    assert.equal(putVault.revision, 1);
    assert.ok(putVault.etag.startsWith('"'));

    const putKeyResp = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/vault/key", {
        method: "PUT",
        headers: {
          Authorization: `Bearer ${tokens[0]}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ envelope: SAMPLE_AUTO_KEY }),
      }),
      env,
      ctx,
    );
    assert.equal(putKeyResp.status, 200);

    // Device 11 reads the bundle and gets both vault + auto_unlock_key
    const bundleResp = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/vault/bundle?include_key=true", {
        headers: { Authorization: `Bearer ${tokens[11]}` },
      }),
      env,
      ctx,
    );
    assert.equal(bundleResp.status, 200);
    const bundle = (await bundleResp.json()) as {
      vault: { etag: string; revision: number };
      auto_unlock_key: { format: string };
    };
    assert.equal(bundle.vault.etag, putVault.etag);
    assert.equal(bundle.auto_unlock_key.format, "orbit-auto-unlock-key-v1");

    // Conditional ETag poll returns 304 Not Modified
    const notModResp = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/vault", {
        headers: {
          Authorization: `Bearer ${tokens[11]}`,
          "If-None-Match": putVault.etag,
        },
      }),
      env,
      ctx,
    );
    assert.equal(notModResp.status, 304);

    const rotate = (etag?: string) =>
      handleRequest(
        new Request("https://orbit-sync.example.workers.dev/v1/vault", {
          method: "PATCH",
          headers: {
            Authorization: `Bearer ${tokens[0]}`,
            ...(etag ? { "If-Match": etag } : {}),
          },
          body: JSON.stringify({
            envelope: { ...SAMPLE_ENVELOPE, ciphertext_b64: "cm90YXRlZA==" },
            revision: 2,
          }),
        }),
        env,
        ctx,
      );
    assert.equal((await rotate()).status, 428);
    assert.equal((await rotate(putVault.etag)).status, 200);
    assert.equal((await rotate(putVault.etag)).status, 412);

    // Deleting auto-unlock key (manual passphrase mode) removes it cleanly
    const delKeyResp = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/vault/key", {
        method: "DELETE",
        headers: { Authorization: `Bearer ${tokens[0]}` },
      }),
      env,
      ctx,
    );
    assert.equal(delKeyResp.status, 200);
    const getDeletedKey = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/vault/key", {
        headers: { Authorization: `Bearer ${tokens[11]}` },
      }),
      env,
      ctx,
    );
    assert.equal(getDeletedKey.status, 404);

    // Single-device logout revokes ONLY device 0; device 11 stays valid
    const logoutResp = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/auth/logout", {
        method: "POST",
        headers: { Authorization: `Bearer ${tokens[0]}` },
      }),
      env,
      ctx,
    );
    assert.equal(logoutResp.status, 200);

    const revokedMe = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/me", {
        headers: { Authorization: `Bearer ${tokens[0]}` },
      }),
      env,
      ctx,
    );
    assert.equal(revokedMe.status, 401);

    const survivingMe = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/me", {
        headers: { Authorization: `Bearer ${tokens[11]}` },
      }),
      env,
      ctx,
    );
    assert.equal(survivingMe.status, 200);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("Google OAuth PKCE flow issues session and stays isolated from GitHub accounts", async () => {
  const db = new SqliteD1Adapter();
  const env = makeEnv(db);
  const { ctx } = makeCtx();

  const originalFetch = globalThis.fetch;
  globalThis.fetch = (async (input: string | URL | Request) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url === "https://oauth2.googleapis.com/token") {
      return new Response(JSON.stringify({ access_token: "ya29.test" }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }
    if (url === "https://openidconnect.googleapis.com/v1/userinfo") {
      return new Response(
        JSON.stringify({
          sub: "109876543210",
          email: "alice@gmail.com",
          name: "Alice",
          picture: "https://lh3.googleusercontent.com/a/alice",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    throw new Error(`Unexpected fetch URL in Google test: ${url}`);
  }) as typeof fetch;

  try {
    const startResp = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/auth/start", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ provider: "google" }),
      }),
      env,
      ctx,
    );
    assert.equal(startResp.status, 200);
    const started = (await startResp.json()) as {
      flow_id: string;
      poll_secret: string;
      authorize_url: string;
    };

    const authzResp = await handleRequest(new Request(started.authorize_url), env, ctx);
    assert.equal(authzResp.status, 302);
    const googleUrl = new URL(authzResp.headers.get("Location")!);
    assert.equal(googleUrl.searchParams.get("scope"), "openid email profile");
    assert.equal(googleUrl.searchParams.get("code_challenge_method"), "S256");
    assert.ok(googleUrl.searchParams.get("code_challenge"));
    const state = googleUrl.searchParams.get("state")!;

    const cbResp = await handleRequest(
      new Request(
        `https://orbit-sync.example.workers.dev/v1/auth/callback/google?code=g_code&state=${encodeURIComponent(state)}`,
      ),
      env,
      ctx,
    );
    assert.equal(cbResp.status, 200);

    const claimResp = await handleRequest(
      new Request("https://orbit-sync.example.workers.dev/v1/auth/poll", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ flow_id: started.flow_id, poll_secret: started.poll_secret }),
      }),
      env,
      ctx,
    );
    const claimed = (await claimResp.json()) as {
      status: string;
      session_token: string;
      user: { provider: string; login: string; name: string };
    };
    assert.equal(claimed.status, "authorized");
    assert.equal(claimed.user.provider, "google");
    assert.equal(claimed.user.login, "alice@gmail.com");
    assert.equal(claimed.user.name, "Alice");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("sliding session extends expiry, denied callback marks flow denied, and invalid vault is rejected", async () => {
  const db = new SqliteD1Adapter();
  const env = makeEnv(db);
  const { ctx, drain } = makeCtx();

  // 1. Denied callback marks flow as denied
  const startResp = await handleRequest(
    new Request("https://orbit-sync.example.workers.dev/v1/auth/start", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ provider: "github" }),
    }),
    env,
    ctx,
  );
  const started = (await startResp.json()) as {
    flow_id: string;
    poll_secret: string;
    authorize_url: string;
  };
  const authzResp = await handleRequest(new Request(started.authorize_url), env, ctx);
  const state = new URL(authzResp.headers.get("Location")!).searchParams.get("state")!;
  const deniedCb = await handleRequest(
    new Request(
      `https://orbit-sync.example.workers.dev/v1/auth/callback/github?error=access_denied&state=${encodeURIComponent(state)}`,
    ),
    env,
    ctx,
  );
  assert.equal(deniedCb.status, 400);
  const deniedPoll = await handleRequest(
    new Request("https://orbit-sync.example.workers.dev/v1/auth/poll", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ flow_id: started.flow_id, poll_secret: started.poll_secret }),
    }),
    env,
    ctx,
  );
  assert.equal(((await deniedPoll.json()) as { status: string }).status, "denied");

  // 2. Seed an active session whose last_used_at_ms is 48 hours ago -> /v1/me slides expiry forward
  const rawToken = "orb_v1_sliding_test_token_0123456789abcdef";
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(rawToken));
  const tokenHash = Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
  const now = Date.now();
  const staleLastUsed = now - 48 * 60 * 60 * 1000;
  const oldExpires = now + 30 * 24 * 60 * 60 * 1000;
  db.db
    .prepare(
      "INSERT INTO users (id, primary_provider, login, name, email, avatar_url, created_at_ms, updated_at_ms) VALUES (?, 'github', 'bob', 'Bob', NULL, NULL, ?, ?)",
    )
    .run("usr_bob", staleLastUsed, staleLastUsed);
  db.db
    .prepare(
      "INSERT INTO sessions (token_hash, user_id, auth_provider, device_label, created_at_ms, last_used_at_ms, expires_at_ms) VALUES (?, 'usr_bob', 'github', 'mac', ?, ?, ?)",
    )
    .run(tokenHash, staleLastUsed, staleLastUsed, oldExpires);

  const meResp = await handleRequest(
    new Request("https://orbit-sync.example.workers.dev/v1/me", {
      headers: { Authorization: `Bearer ${rawToken}` },
    }),
    env,
    ctx,
  );
  assert.equal(meResp.status, 200);
  await drain();

  const updatedRow = db.db
    .prepare("SELECT expires_at_ms FROM sessions WHERE token_hash = ?")
    .get(tokenHash) as { expires_at_ms: number };
  assert.ok(updatedRow.expires_at_ms > oldExpires + 300 * 24 * 60 * 60 * 1000);

  // 3. Malformed vault payload rejected with 400
  const badVaultResp = await handleRequest(
    new Request("https://orbit-sync.example.workers.dev/v1/vault", {
      method: "PUT",
      headers: {
        Authorization: `Bearer ${rawToken}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ envelope: { format: "orbit-cloud-vault/v1" } }),
    }),
    env,
    ctx,
  );
  assert.equal(badVaultResp.status, 400);
});

test("paired route directory is isolated from accounts, rejects unauthorized writes and stale revisions", async () => {
  const db = new SqliteD1Adapter();
  const env = makeEnv(db);
  const { ctx } = makeCtx();
  const cap = randomBase64Url(32);
  const slot = await sha256Hex(cap);
  const url = "https://example.test/v1/relay-routes/" + slot;
  const get = () => handleRequest(new Request(url), env, ctx);
  const put = (value: unknown, authorization = cap) => handleRequest(new Request(url, {
    method: "PUT", headers: { Authorization: "Bearer " + authorization }, body: JSON.stringify(value),
  }), env, ctx);
  const hint = { issued_at_ms: Date.now(), ciphertext: randomBase64Url(67) };
  assert.equal((await get()).status, 404);
  assert.equal((await put(hint, slot)).status, 403);
  assert.equal((await put(hint, randomBase64Url(32))).status, 403);
  assert.equal((await put({ ...hint, issued_at_ms: Date.now() - 600_000 })).status, 400);
  assert.equal((await put({ ...hint, ciphertext: "a".repeat(4096) })).status, 400);
  assert.equal((await put({ ...hint, host: "plaintext" })).status, 400);
  assert.equal((await put(hint)).status, 204);
  assert.equal((await put(hint)).status, 409);
  const newer = { issued_at_ms: hint.issued_at_ms + 1, ciphertext: randomBase64Url(72) };
  assert.equal((await put(newer)).status, 204);
  assert.equal((await put(hint)).status, 409);
  const response = await get();
  assert.equal(response.headers.get("Cache-Control"), "no-store");
  assert.deepEqual(await response.json(), newer);
  assert.equal(db.db.prepare("SELECT COUNT(*) FROM vaults").get()?.["COUNT(*)"], 0);
  db.db.exec("UPDATE relay_routes SET issued_at_ms = 1");
  assert.equal((await get()).status, 404);
});

test("relay directory bounds anonymous slot creation and keeps existing writers working", async () => {
  const db = new SqliteD1Adapter();
  const { ctx } = makeCtx();
  const env = makeEnv(db);
  const now = Date.now();
  const cap = randomBase64Url(32);
  const send = async (credential: string, when: number) => handleRequest(new Request(
    "https://example.test/v1/relay-routes/" + await sha256Hex(credential),
    { method: "PUT", headers: { Authorization: "Bearer " + credential },
      body: JSON.stringify({ issued_at_ms: when, ciphertext: randomBase64Url(67) }) },
  ), env, ctx);
  assert.equal((await send(cap, now)).status, 204);
  const bucket = db.db.prepare("SELECT writer_bucket FROM relay_routes").get()?.writer_bucket;
  for (let i = 1; i < 128; i += 1) {
    db.db.prepare("INSERT INTO relay_routes VALUES (?,?,?,?)").run(String(i), "test", now, bucket);
  }
  assert.equal((await send(randomBase64Url(32), now)).status, 429);
  assert.equal((await send(cap, now + 1)).status, 204);
  db.db.exec("UPDATE relay_routes SET issued_at_ms=0");
  assert.equal((await send(randomBase64Url(32), now)).status, 204);
});
